function Resolve-DedupProtectedPath {
    [CmdletBinding()]
    param([string[]] $ProtectedPaths, [string[]] $CloudRoots)

    foreach ($prefix in $ProtectedPaths) {
        if ([string]::IsNullOrWhiteSpace($prefix)) { continue }
        if (Test-DedupDrivePath $prefix) {
            Normalize-DedupPath -Path $prefix -Source Drive
        } else {
            $resolved = Resolve-DedupLocalSafePath -Path $prefix -CloudRoots $CloudRoots -AllowMissing
            if ($resolved) { $resolved } else { Normalize-DedupPath -Path $prefix -Source Local }
        }
    }
}

function Test-DedupProtectedPath {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [ValidateSet('Local', 'Drive')] [string] $Source,
        [string[]] $ProtectedPaths = @()
    )

    foreach ($prefix in $ProtectedPaths) {
        if ([string]::IsNullOrWhiteSpace($prefix)) { continue }
        $remote = Test-DedupDrivePath $prefix
        if (($Source -eq 'Drive') -ne $remote) { continue }
        if (Test-DedupPathPrefix -Path $Path -Prefix $prefix -Source $Source) { return $true }
    }
    return $false
}

function Select-DedupSurvivor {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object[]] $Entries,
        [ValidateSet('Newest', 'Oldest', 'LocalFirst', 'DriveFirst', 'ShortestPath')] [string] $KeepPolicy = 'LocalFirst'
    )

    $preferred = switch ($KeepPolicy) {
        'Newest' { @{ Expression = { $_.LastWriteTimeUtcTicks }; Descending = $true } }
        'Oldest' { @{ Expression = { $_.LastWriteTimeUtcTicks }; Descending = $false } }
        'LocalFirst' { @{ Expression = { [int]($_.Source -ne 'Local') }; Descending = $false } }
        'DriveFirst' { @{ Expression = { [int]($_.Source -ne 'Drive') }; Descending = $false } }
        'ShortestPath' { @{ Expression = { $_.FullPath.Length }; Descending = $false } }
    }
    $active = @($Entries | Where-Object { -not $_.Deleted })
    if ($active.Count -eq 0) { throw 'SAFETY_ABORT: No active copy is available for survivor selection.' }
    $ranked = @($active | Sort-Object -Stable -Culture 'en-US' -CaseSensitive -Property `
            @{ Expression = { [int](-not $_.IsProtected) }; Descending = $false }, $preferred,
            @{ Expression = { $_.LastWriteTimeUtcTicks }; Descending = $false },
            @{ Expression = { $_.FullPath.Length }; Descending = $false }, 'FullPath')
    return $ranked[0]
}
