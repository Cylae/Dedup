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

function Test-DedupEntryPath {
    param([Parameter(Mandatory)]$Entry, [Parameter(Mandatory)][string]$Path)

    $left = Normalize-DedupPath -Path $Entry.FullPath -Source $Entry.Source
    try { $right = Normalize-DedupPath -Path $Path -Source $Entry.Source }
    catch { return $false }
    $comparison = if ($Entry.Source -eq 'Drive') { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
    return [string]::Equals($left, $right, $comparison)
}

function Assert-DedupRemoteEvidence {
    param([Parameter(Mandatory)]$Entry, [Parameter(Mandatory)][string]$Algorithm, [string[]]$CloudRoots)

    try {
        $fresh = Get-DedupDriveStat -Path $Entry.FullPath -CloudRoots $CloudRoots
        if (-not $fresh -or -not $Entry.DriveId -or ![string]::Equals($fresh.DriveId, $Entry.DriveId, [StringComparison]::Ordinal) -or
            $fresh.SizeBytes -ne $Entry.SizeBytes -or $fresh.$Algorithm -ne $Entry.$Algorithm -or
            $fresh.LastWriteTimeUtcTicks -ne $Entry.LastWriteTimeUtcTicks) {
            throw 'Drive ID, size, last-write time or checksum differs from the scan.'
        }
        foreach ($digest in @('SHA256', 'MD5')) {
            if ($Entry.$digest -and $fresh.$digest -ne $Entry.$digest) {
                throw "Drive $digest differs from the scan."
            }
        }
    }
    catch {
        throw "SAFETY_ABORT_DRIFT: Drive verification failed for '$($Entry.FullPath)'. $($_.Exception.Message)"
    }
}

function Open-DedupLocalEvidence {
    param(
        [Parameter(Mandatory)]$Entry,
        [string]$Path = $Entry.FullPath,
        [Parameter(Mandatory)][string]$Algorithm,
        [string[]]$CloudRoots,
        $Memo
    )

    $lease = $null
    try {
        $canonical = Resolve-DedupLocalSafePath -Path $Path -CloudRoots $CloudRoots
        if (!$canonical -or ![string]::Equals($canonical, $Path, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'The path or an ancestor is unavailable, a reparse point, offline or on an excluded volume.'
        }
        $key = 'Local|{0}|{1}|{2}' -f (Normalize-DedupPath -Path $Path -Source Local).ToUpperInvariant(),
            $Entry.$Algorithm, $Entry.LastWriteTimeUtcTicks
        $reuse = $Memo -and $Memo.Lease -and [string]::Equals($Memo.Key, $key, [StringComparison]::Ordinal)
        if ($reuse) {
            $lease = $Memo.Lease
            $byName = [DedupMaster.Native.DedupNativeV3]::GetIdentity($Path)
            if ($byName.InodeKey -ne $Entry.InodeKey -or $byName.LastWriteTimeUtcTicks -ne $Entry.LastWriteTimeUtcTicks -or
                $byName.SizeBytes -ne $Entry.SizeBytes) {
                throw 'The verified pathname no longer identifies the expected file.'
            }
        }
        else {
            $lease = [DedupMaster.Native.DedupNativeV3]::OpenVerifiedFile($Path)
        }
        $identity = $lease.Identity
        if ($identity.SizeBytes -ne $Entry.SizeBytes -or
            $identity.LastWriteTimeUtcTicks -ne $Entry.LastWriteTimeUtcTicks -or
            $identity.InodeKey -ne $Entry.InodeKey -or $identity.VolumeRoot -ne $Entry.VolumeRoot -or
            $identity.VolumeSerialNumber -ne $Entry.VolumeSerialNumber -or $identity.FileSystem -ne $Entry.FileSystem) {
            throw 'Local volume, inode, size or last-write time differs from the scan.'
        }
        if (!$reuse) {
            $hash = $lease.Hash($false)
            if (-not $Entry.$Algorithm -or $hash.$Algorithm -ne $Entry.$Algorithm -or
                ($Entry.SHA256 -and $hash.SHA256 -ne $Entry.SHA256)) {
                throw 'Local cryptographic digest differs from the scan.'
            }
            if ($Memo) {
                if ($Memo.Lease) { $Memo.Lease.Dispose() }
                $Memo.Key = $key
                $Memo.Lease = $lease
            }
        }
        return $lease
    }
    catch {
        if ($lease -and (-not $Memo -or $lease -ne $Memo.Lease)) { $lease.Dispose() }
        throw "SAFETY_ABORT_DRIFT: Local verification failed for '$Path'. $($_.Exception.Message)"
    }
}

function Assert-DedupPeerPolicy {
    param(
        [Parameter(Mandatory)]$Entry,
        [Parameter(Mandatory)]$Identity,
        [string[]]$ProtectedPaths,
        [switch]$OverrideProtection
    )

    $paths = [DedupMaster.Native.DedupNativeV3]::GetHardlinkPaths($Entry.FullPath)
    if ($paths.Count -ne $Identity.NumberOfLinks -or $Identity.NumberOfLinks -ne $Entry.LinkCount) {
        throw "SAFETY_ABORT_DRIFT: Incomplete or changed hardlink peers for '$($Entry.FullPath)'."
    }
    $expected = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in $Entry.PeerPaths) {
        [void]$expected.Add((Normalize-DedupPath -Path $path -Source Local))
    }
    foreach ($path in $paths) {
        $normal = Normalize-DedupPath -Path $path -Source Local
        if (-not $expected.Remove($normal)) {
            throw "SAFETY_ABORT_DRIFT: Hardlink peer changed for '$($Entry.FullPath)'."
        }
        if (-not $OverrideProtection -and (Test-DedupProtectedPath -Path $normal -Source Local -ProtectedPaths $ProtectedPaths)) {
            throw "SAFETY_ABORT: Protected hardlink peer '$normal'."
        }
    }
    if ($expected.Count) {
        throw "SAFETY_ABORT_DRIFT: Hardlink peer changed for '$($Entry.FullPath)'."
    }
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
