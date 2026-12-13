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

    $best = $null
    foreach ($candidate in $Entries) {
        if ($candidate.Deleted) { continue }
        if (!$best) { $best = $candidate; continue }
        # Negative means the candidate wins. Keep timestamps as Int64 so files
        # just one NTFS tick apart remain distinct regardless of locale.
        $order = [int]$best.IsProtected - [int]$candidate.IsProtected
        if ($order -eq 0) {
            $order = switch ($KeepPolicy) {
                'Newest' { ([long]$best.LastWriteTimeUtcTicks).CompareTo([long]$candidate.LastWriteTimeUtcTicks) }
                'Oldest' { ([long]$candidate.LastWriteTimeUtcTicks).CompareTo([long]$best.LastWriteTimeUtcTicks) }
                'LocalFirst' { [int]($best.Source -eq 'Local') - [int]($candidate.Source -eq 'Local') }
                'DriveFirst' { [int]($best.Source -eq 'Drive') - [int]($candidate.Source -eq 'Drive') }
                'ShortestPath' { $candidate.FullPath.Length - $best.FullPath.Length }
            }
        }
        if ($order -eq 0) { $order = ([long]$candidate.LastWriteTimeUtcTicks).CompareTo([long]$best.LastWriteTimeUtcTicks) }
        if ($order -eq 0) { $order = $candidate.FullPath.Length - $best.FullPath.Length }
        if ($order -eq 0) { $order = [string]::CompareOrdinal($candidate.FullPath, $best.FullPath) }
        if ($order -lt 0) { $best = $candidate }
    }
    if (!$best) { throw 'SAFETY_ABORT: No active copy is available for survivor selection.' }
    return $best
}
