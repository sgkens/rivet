function Get-ConventionalCommitVersion {
    <#
    .SYNOPSIS
        Calculates the next release version from Conventional Commits.
    .DESCRIPTION
        Applies the highest required bump once after the nearest reachable release
        tag. Configured tagging selects the production prefix and suffix.
        Without configuration, stable tags take precedence over -release tags.
    .PARAMETER Tagging
        Repository tagging configuration. Plain snapshots are excluded when a
        production suffix is configured.
    .PARAMETER Base
        An explicit reachable version tag, including a legacy stable tag.
    .PARAMETER IncludeInputs
        Includes the classified commits in the result for diagnostics.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [ValidateNotNull()][string[]]$MinorTypes = @('feat'),
        [ValidateNotNull()][string[]]$PatchTypes = @('fix', 'perf'),
        [string]$RepositoryRoot = (Get-Location).Path,
        [object]$Tagging,
        [string]$Base,
        [switch]$IncludeInputs
    )

    $ErrorActionPreference = 'Stop'
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        throw 'Git is required to calculate the repository version.'
    }

    $repositoryPath = [System.IO.Path]::GetFullPath($RepositoryRoot)
    $insideWorkTree = & git -C $repositoryPath rev-parse --is-inside-work-tree 2>$null
    if ($LASTEXITCODE -ne 0 -or $insideWorkTree -ne 'true') {
        throw "Not inside a Git worktree: '$repositoryPath'."
    }

    $minorLookup = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $patchLookup = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($type in $MinorTypes) {
        if ([string]::IsNullOrWhiteSpace($type)) { throw 'MinorTypes cannot contain an empty value.' }
        [void]$minorLookup.Add($type.Trim())
    }
    foreach ($type in $PatchTypes) {
        if ([string]::IsNullOrWhiteSpace($type)) { throw 'PatchTypes cannot contain an empty value.' }
        if ($minorLookup.Contains($type.Trim())) { throw "Commit type '$type' cannot exist in both MinorTypes and PatchTypes." }
        [void]$patchLookup.Add($type.Trim())
    }

    $core = '(?<major>0|[1-9][0-9]*)\.(?<minor>0|[1-9][0-9]*)\.(?<patch>0|[1-9][0-9]*)'
    $prefix = if ($null -ne $Tagging) { [regex]::Escape([string]$Tagging.prefix) } else { 'v?' }
    $suffix = if ($null -ne $Tagging) { [regex]::Escape([string]$Tagging.releaseSuffix) } else { '' }
    $tagPattern = "^$prefix$core$suffix$"
    $lastTag = $null
    $tagMatch = $null
    $commitsScanned = 0
    $bumpRank = 0
    $bumpTypes = @('none', 'patch', 'minor', 'major')
    $inputs = [System.Collections.Generic.List[object]]::new()

    $null = & git -C $repositoryPath rev-parse --verify HEAD 2>$null
    $hasCommits = $LASTEXITCODE -eq 0
    if ($Base -or $hasCommits) {
        if ($Base) {
            $tagMatch = [regex]::Match($Base, "^(?:v?|$prefix)$core(?:-release|$suffix)?$")
            if (-not $tagMatch.Success) { throw "Base '$Base' must be a SemVer release tag." }
            $null = & git -C $repositoryPath merge-base --is-ancestor "refs/tags/$Base" HEAD 2>$null
            if ($LASTEXITCODE -ne 0) { throw "Base tag '$Base' does not exist or is not reachable from HEAD." }
            $lastTag = $Base
        } else {
            $tags = @(& git -C $repositoryPath tag --list)
            if ($LASTEXITCODE -ne 0) { throw "Unable to list release tags in '$repositoryPath'." }
            $matchingTags = @($tags.Where({ $_ -cmatch $tagPattern }))
            if ($null -eq $Tagging -and -not $matchingTags.Count) {
                $tagPattern = "^v?$core-release$"
                $matchingTags = @($tags.Where({ $_ -cmatch $tagPattern }))
            }

            if ($matchingTags.Count) {
                $describeArgs = @('describe', '--tags', '--abbrev=0') + @(
                    foreach ($tag in $matchingTags) { "--match=$tag" }
                )
                $lastTag = & git -C $repositoryPath @describeArgs 2>$null
                if ($LASTEXITCODE -ne 0 -or -not $lastTag) {
                    throw 'Matching release tags exist, but none is reachable from HEAD. Fetch complete history or select a reachable baseline.'
                }
                $tagMatch = [regex]::Match($lastTag, $tagPattern)
            } elseif ((& git -C $repositoryPath rev-parse --is-shallow-repository) -eq 'true') {
                throw 'No matching release tag is reachable in this shallow checkout. Fetch complete history and tags before calculating a version.'
            }
        }

        $logArgs = @('log', '--no-color', '--format=%s%x1f%b%x1e')
        if ($lastTag) { $logArgs += "refs/tags/$lastTag..HEAD" }
        $rawLog = (& git -C $repositoryPath @logArgs) -join "`n"
        if ($LASTEXITCODE -ne 0) { throw "Unable to read Git history from '$repositoryPath'." }
        foreach ($commit in ($rawLog -split [char]0x1e)) {
            if ([string]::IsNullOrWhiteSpace($commit)) { continue }
            $commitsScanned++
            $parts = $commit -split [char]0x1f, 2
            $subject = $parts[0].Trim()
            $body = if ($parts.Count -gt 1) { $parts[1] } else { '' }
            if (-not $subject) { continue }
            $parsed = ConvertFrom-ConventionalCommit -Subject $subject -Body $body
            $rank = if ($parsed.Breaking) { 3 }
                    elseif ($parsed.IsConventional -and $minorLookup.Contains($parsed.Type)) { 2 }
                    elseif ($parsed.IsConventional -and $patchLookup.Contains($parsed.Type)) { 1 }
                    else { 0 }
            $bumpRank = [Math]::Max($bumpRank, $rank)
            if ($IncludeInputs) { $inputs.Add([pscustomobject]@{ Subject = $subject; BumpType = $bumpTypes[$rank] }) }
        }
    }

    [uint64]$major = if ($tagMatch) { $tagMatch.Groups['major'].Value } else { 0 }
    [uint64]$minor = if ($tagMatch) { $tagMatch.Groups['minor'].Value } else { 0 }
    [uint64]$patch = if ($tagMatch) { $tagMatch.Groups['patch'].Value } else { 0 }
    switch ($bumpRank) {
        3 { $major++; $minor = 0; $patch = 0 }
        2 { $minor++; $patch = 0 }
        1 { $patch++ }
    }

    $result = [ordered]@{
        Version        = "$major.$minor.$patch"
        LastTag        = $lastTag
        CommitsScanned = $commitsScanned
        BumpType       = $bumpTypes[$bumpRank]
    }
    if ($IncludeInputs) { $result.Inputs = $inputs.ToArray() }
    [pscustomobject]$result
}
