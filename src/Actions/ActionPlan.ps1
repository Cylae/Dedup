function Get-DedupPairAlgorithm {
    param([Parameter(Mandatory)]$Survivor, [Parameter(Mandatory)]$Target)

    if ($Survivor.SizeBytes -ne $Target.SizeBytes) {
        throw 'SAFETY_ABORT: Scan entries have different file lengths.'
    }
    if ($Survivor.SHA256 -and $Target.SHA256) {
        if ($Survivor.SHA256 -ne $Target.SHA256) {
            throw 'SAFETY_ABORT: Scan entries have different SHA-256 digests.'
        }
        return 'SHA256'
    }
    if (($Survivor.Source -eq 'Drive' -or $Target.Source -eq 'Drive') -and
        $Survivor.MD5 -and $Target.MD5 -and $Survivor.MD5 -eq $Target.MD5) {
        return 'MD5'
    }
    throw 'SAFETY_ABORT: The entries do not have a matching supported digest.'
}

function Test-DedupEntryProtection {
    param([Parameter(Mandatory)]$Entry, [string[]]$ProtectedPaths)

    if ($Entry.IsProtected) { return $true }
    $paths = if ($Entry.Source -eq 'Local') { @($Entry.FullPath) + @($Entry.PeerPaths) } else { @($Entry.FullPath) }
    foreach ($path in $paths) {
        if (Test-DedupProtectedPath -Path $path -Source $Entry.Source -ProtectedPaths $ProtectedPaths) { return $true }
    }
    return $false
}

function Test-DedupCanHardlink {
    param([Parameter(Mandatory)]$Survivor, [Parameter(Mandatory)]$Target)

    return ($Survivor.Source -eq 'Local' -and $Target.Source -eq 'Local' -and
        $Survivor.FileSystem -eq 'NTFS' -and $Target.FileSystem -eq 'NTFS' -and
        $Survivor.VolumeRoot -eq $Target.VolumeRoot -and
        $Survivor.VolumeSerialNumber -eq $Target.VolumeSerialNumber -and
        $Survivor.InodeKey -ne $Target.InodeKey -and $Survivor.LinkCount -lt 1023 -and
        $Target.LinkCount -eq 1 -and $Survivor.SHA256 -and $Survivor.SHA256 -eq $Target.SHA256)
}

function ConvertTo-DedupPlanRow {
    param($Group, $Survivor, $Target, [string]$Action, [switch]$AllowPeerRemoval)

    [pscustomobject]@{
        GroupId = $Group.Id
        Action = $Action
        TargetSource = $Target.Source
        TargetPath = $Target.FullPath
        SurvivorSource = $Survivor.Source
        SurvivorPath = $Survivor.FullPath
        SizeBytes = $Target.SizeBytes
        PeerCount = $Target.LinkCount
        PotentialReclaimableBytes = if ($Target.Source -eq 'Drive' -or $Target.LinkCount -eq 1 -or $AllowPeerRemoval) {
            $Target.SizeBytes
        } else { 0 }
        HardlinkReclaimableLogicalBytes = if ($Action -eq 'HardlinkLocal') { $Target.SizeBytes } else { 0 }
    }
}

function Test-DedupExcludedEntry {
    param($Entry, [string[]]$ExcludedExtensions)

    foreach ($path in @($Entry.FullPath) + @($Entry.PeerPaths)) {
        if ([IO.Path]::GetExtension($path).ToLowerInvariant() -in $ExcludedExtensions) { return $true }
    }
    return $false
}

function Get-DedupActiveEntry {
    param($Group, [string[]]$ProtectedPaths, [string[]]$ExcludedExtensions)

    foreach ($entry in $Group.Entries) {
        if ($entry.Deleted) { continue }
        if ($ExcludedExtensions -and (Test-DedupExcludedEntry -Entry $entry -ExcludedExtensions $ExcludedExtensions)) { continue }
        if (!$entry.IsProtected -and $ProtectedPaths -and
            (Test-DedupEntryProtection -Entry $entry -ProtectedPaths $ProtectedPaths)) {
            # A preview can tighten the saved policy without changing the caller's scan.
            $copy = $entry.PSObject.Copy()
            $copy.IsProtected = $true
            $copy
        } else { $entry }
    }
}

function Get-DedupActionPlan {
    param(
        [Parameter(Mandatory)]$Scan,
        [Parameter(Mandatory)][string]$Strategy,
        [string]$KeepPolicy = 'LocalFirst',
        [string[]]$ProtectedPaths,
        [string[]]$ExcludedExtensions,
        [switch]$AllowPeerRemoval
    )

    if ($Strategy -eq 'AuditOnly') { return }
    foreach ($group in @($Scan.Groups | Sort-Object -Stable -Culture en-US -CaseSensitive -Property Id)) {
        $entries = @(Get-DedupActiveEntry -Group $group -ProtectedPaths $ProtectedPaths -ExcludedExtensions $ExcludedExtensions)
        if ($entries.Count -lt 2) { continue }
        if ($Strategy -eq 'HardlinkOnly') {
            $localVolumes = $entries | Where-Object { $_.Source -eq 'Local' -and $_.FileSystem -eq 'NTFS' } |
                Group-Object VolumeRoot, VolumeSerialNumber
            foreach ($volume in @($localVolumes | Sort-Object Name)) {
                if ($volume.Count -lt 2) { continue }
                $canonical = Select-DedupSurvivor -Entries $volume.Group -KeepPolicy $KeepPolicy
                if ($canonical.IsProtected) { continue }
                $capacity = 1023 - $canonical.LinkCount
                foreach ($target in @($volume.Group | Sort-Object -Stable -Culture en-US -CaseSensitive -Property FullPath)) {
                    if ($capacity -lt 1) { break }
                    if (-not $target.IsProtected -and (Test-DedupCanHardlink -Survivor $canonical -Target $target)) {
                        ConvertTo-DedupPlanRow -Group $group -Survivor $canonical -Target $target -Action HardlinkLocal
                        $capacity--
                    }
                }
            }
            continue
        }
        $canonical = Select-DedupSurvivor -Entries $entries -KeepPolicy $KeepPolicy
        $capacity = 1023 - $canonical.LinkCount
        foreach ($target in @($entries | Sort-Object -Stable -Culture en-US -CaseSensitive -Property Source, FullPath)) {
            if ($target -eq $canonical -or $target.IsProtected) { continue }
            $action = $null
            if ($target.Source -eq 'Drive' -and $Strategy -in @('SmartTrash', 'TrashOnly')) {
                $action = 'TrashDrive'
            }
            elseif ($capacity -gt 0 -and $Strategy -in @('SmartQuarantine', 'SmartTrash') -and
                -not $canonical.IsProtected -and (Test-DedupCanHardlink -Survivor $canonical -Target $target)) {
                $action = 'HardlinkLocal'
                $capacity--
            }
            elseif ($target.Source -eq 'Local' -and $Strategy -in @('SmartQuarantine', 'QuarantineOnly') -and
                ($target.LinkCount -eq 1 -or ($AllowPeerRemoval -and $target.InScopePeerPaths.Count -eq $target.LinkCount))) {
                $action = 'QuarantineLocal'
            }
            if ($action) {
                ConvertTo-DedupPlanRow -Group $group -Survivor $canonical -Target $target -Action $action -AllowPeerRemoval:$AllowPeerRemoval
            }
        }
    }
}
