function Invoke-DedupActionBatch {
    param(
        [Parameter(Mandatory)]$Scan,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Plan,
        [switch]$Live,
        [string]$ExecutionToken,
        [string]$OverrideToken,
        [switch]$AllowPeerRemoval,
        [ValidateSet('Quarantine', 'SameDriveQuarantine', 'RecycleBin')][string]$LocalDeleteMode = 'Quarantine',
        [string[]]$ProtectedPaths,
        [string[]]$CustomCloudExclusions,
        [string[]]$ExcludedExtensions,
        [string]$KeepPolicy,
        [string]$StateDirectory = (Get-DedupStateDirectory),
        [switch]$PersistScan,
        [long]$RecycleMaxBytes = 4GB
    )

    if ($WhatIfPreference -or -not (Confirm-DedupExecution -Live:$Live -ExecutionToken $ExecutionToken -RequiredToken EXECUTE)) {
        return [pscustomobject]@{
            DryRun = $true; Plan = $Plan; Results = @(); WalPath = $null
            ScanSnapshotPath = $null; ScanSnapshotError = $null
        }
    }
    $gate = Enter-DedupMutation
    $wal = $null
    $memo = [pscustomobject]@{ Key = $null; Lease = $null; Path = $null }
    try {
        $config = Get-DedupConfig -StateDirectory $StateDirectory -CustomCloudExclusions $CustomCloudExclusions
        $CustomCloudExclusions = @($config.CustomCloudExclusions) + ($CustomCloudExclusions ?? @()) + @($Scan.CloudRoots)
        $ProtectedPaths = @($config.ProtectedPaths) + ($ProtectedPaths ?? @()) + @($Scan.ProtectedPaths)
        $cloudRoots = @(Get-DedupCloudRoots -CustomCloudExclusions $CustomCloudExclusions)
        $StateDirectory = Get-DedupStateDirectory -StateDirectory $StateDirectory -CloudRoots $cloudRoots
        Assert-DedupStateScope -StateDirectory $StateDirectory -CloudRoots $cloudRoots
        $wal = New-DedupWal -StateDirectory $StateDirectory
        $ProtectedPaths = @(Resolve-DedupProtectedPath -ProtectedPaths $ProtectedPaths -CloudRoots $cloudRoots)
        $overrideProtection = [string]::Equals($OverrideToken, 'OVERRIDE', [StringComparison]::Ordinal)
        $validation = @{
            Scan = $Scan
            Plan = $Plan
            ProtectedPaths = $ProtectedPaths
            ExcludedExtensions = @($config.ExcludedExtensions) + @(ConvertTo-DedupExtension -Extensions $ExcludedExtensions)
            OverrideProtection = $overrideProtection
            AllowPeerRemoval = $AllowPeerRemoval
        }
        $operations = @(Resolve-DedupBatchPlan @validation)
        $changed = @{}
        $results = [Collections.Generic.List[object]]::new()
        foreach ($operation in $operations) {
            $group = $operation.Group
            $survivor = $operation.Survivor
            $target = $operation.Target
            $action = $operation.Action
            $algorithm = $operation.Algorithm
            foreach ($endpoint in $survivor, $target) {
                if ($endpoint.Source -eq 'Local') {
                    foreach ($peer in @($endpoint.FullPath) + @($endpoint.PeerPaths)) {
                        $resolvedPeer = Resolve-DedupLocalSafePath -Path $peer -CloudRoots $cloudRoots
                        if (!$resolvedPeer) {
                            throw "SAFETY_ABORT_DRIFT: Missing, excluded or unsafe peer '$peer'."
                        }
                        if (Test-DedupStateEntry -Path $resolvedPeer -StateDirectory $StateDirectory) {
                            throw 'SAFETY_ABORT: A duplicate endpoint overlaps an operational file or recovery path.'
                        }
                    }
                }
            }
            if ($memo.Lease -and ($survivor.Source -ne 'Local' -or -not (Test-DedupEntryPath -Entry $survivor -Path $memo.Path))) {
                $memo.Lease.Dispose()
                $memo.Key = $null
                $memo.Lease = $null
            }
            if ($survivor.Source -eq 'Local') {
                $survivorLease = Open-DedupLocalEvidence -Entry $survivor -Algorithm $algorithm -CloudRoots $cloudRoots -Memo $memo
                $memo.Path = $survivor.FullPath
                if ($action -eq 'HardlinkLocal') {
                    Assert-DedupPeerPolicy -Entry $survivor -Identity $survivorLease.Identity -ProtectedPaths $ProtectedPaths -OverrideProtection:$overrideProtection
                }
            }
            $targetPaths = @($target.FullPath)
            $targetPeers = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            if ($target.Source -eq 'Local') {
                $targetLease = Open-DedupLocalEvidence -Entry $target -Algorithm $algorithm -CloudRoots $cloudRoots
                try {
                    Assert-DedupPeerPolicy -Entry $target -Identity $targetLease.Identity -ProtectedPaths $ProtectedPaths -OverrideProtection:$overrideProtection
                    foreach ($peer in $target.PeerPaths) {
                        [void]$targetPeers.Add((Normalize-DedupPath -Path $peer -Source Local))
                    }
                    if ($target.LinkCount -gt 1) {
                        if (-not $AllowPeerRemoval -or $target.InScopePeerPaths.Count -ne $target.LinkCount) {
                            throw 'SAFETY_ABORT: Hardlink peers require explicit allowance and complete in-scope coverage.'
                        }
                        $targetPaths = @($target.InScopePeerPaths | Sort-Object)
                        $expectedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                        foreach ($peer in $target.PeerPaths) {
                            [void]$expectedPaths.Add((Normalize-DedupPath -Path $peer -Source Local))
                        }
                        foreach ($peer in $targetPaths) {
                            if (-not $expectedPaths.Remove((Normalize-DedupPath -Path $peer -Source Local)) -or
                                -not (Test-DedupLocalPath -Path $peer -CloudRoots $cloudRoots)) {
                                throw "SAFETY_ABORT: Unsafe or unavailable hardlink peer '$peer'."
                            }
                        }
                    }
                }
                finally { $targetLease.Dispose() }
            }
            foreach ($path in $targetPaths) {
                $quarantine = $null
                $backup = $null
                $fallback = $null
                $recycle = $false
                if ($action -eq 'QuarantineLocal') {
                    $quarantine = Get-DedupQuarantinePath -Path $path -SessionStamp $wal.SessionStamp -VolumeRoot $target.VolumeRoot
                    if (!(Test-DedupLocalPath -Path $quarantine -CloudRoots $cloudRoots -AllowMissing) -or
                        (Test-DedupProtectedPath -Path $quarantine -Source Local -ProtectedPaths $ProtectedPaths) -or
                        (Test-DedupOccupiedPath -Path $quarantine)) {
                        throw 'SAFETY_ABORT: Quarantine destination is excluded, protected or occupied.'
                    }
                    if ($LocalDeleteMode -eq 'RecycleBin') {
                        $fallback = Get-DedupRecycleFallback -Path $path -VolumeRoot $target.VolumeRoot -SizeBytes $target.SizeBytes -RecycleMaxBytes $RecycleMaxBytes
                        if (-not $fallback -and $target.LinkCount -gt 1) {
                            $fallback = 'The peer set is retained together for journaled restoration.'
                        }
                        if (-not $fallback -and $quarantine.Length -ge 255) {
                            $fallback = 'The verified staging path has at least 255 characters.'
                        }
                        $recycle = -not $fallback
                    }
                }
                elseif ($action -eq 'HardlinkLocal') {
                    $suffix = ".dedup_bak_$([guid]::NewGuid().ToString('N'))"
                    $backup = if ([IO.Path]::GetFileName($path).Length + $suffix.Length -le 255) {
                        "$path$suffix"
                    } else { [IO.Path]::Combine([IO.Path]::GetDirectoryName($path), $suffix) }
                }
                $record = [ordered]@{
                    OperationId = [guid]::NewGuid().ToString()
                    Action = $action
                    SourcePath = $path
                    TargetPath = $path
                    SurvivorPath = $survivor.FullPath
                    QuarantinePath = $quarantine
                    BackupPath = $backup
                    SizeBytes = $target.SizeBytes
                    SHA256 = $target.SHA256
                    MD5 = $target.MD5
                    InodeKey = $target.InodeKey
                    DriveId = $target.DriveId
                    FallbackReason = $fallback
                }
                Invoke-DedupJournaledOperation -Wal $wal -Record $record -Operation {
                    if ($survivor.Source -eq 'Drive') {
                        Assert-DedupRemoteEvidence -Entry $survivor -Algorithm $algorithm -CloudRoots $cloudRoots
                    }
                    else {
                        [void](Open-DedupLocalEvidence -Entry $survivor -Algorithm $algorithm -CloudRoots $cloudRoots -Memo $memo)
                    }
                    switch ($action) {
                        'TrashDrive' { Invoke-DedupDriveTrash -Target $target -Algorithm $algorithm -CloudRoots $cloudRoots }
                        'HardlinkLocal' {
                            # The native operation holds its own verified survivor lease and owns rollback.
                            $memo.Lease.Dispose()
                            $memo.Lease = $null
                            $memo.Key = $null
                            Invoke-DedupHardlinkSwap -Survivor $survivor -Target $target -BackupPath $backup
                        }
                        'QuarantineLocal' {
                            New-DedupSafeDirectory -Path ([IO.Path]::GetDirectoryName($quarantine)) -CloudRoots $cloudRoots
                            if (-not (Test-DedupLocalPath -Path $path -CloudRoots $cloudRoots)) {
                                throw "SAFETY_ABORT_DRIFT: Target path changed '$path'."
                            }
                            [DedupMaster.Native.DedupNativeV3]::MoveVerifiedFile(
                                $path, $quarantine, $target.SHA256, $target.InodeKey, [string[]]@($targetPeers),
                                $target.LastWriteTimeUtcTicks
                            )
                        }
                    }
                }
                $results.Add([pscustomobject]$record)
                if ($action -eq 'QuarantineLocal') {
                    [void]$targetPeers.Remove((Normalize-DedupPath -Path $path -Source Local))
                    [void]$targetPeers.Add($quarantine)
                }
                if ($recycle) {
                    $results.Add((Invoke-DedupRecycleStagedFile -Wal $wal -QuarantineRecord $record -Survivor $survivor -Target $target -Algorithm $algorithm -CloudRoots $cloudRoots -Memo $memo))
                }
            }
            if ($action -eq 'HardlinkLocal') {
                $survivor.PeerPaths = @($survivor.PeerPaths) + $target.FullPath
                $survivor.InScopePeerPaths = @($survivor.InScopePeerPaths) + $target.FullPath
                $survivor.LinkCount++
            }
            $target.Deleted = $true
            $changed[$group.Id] = $group
        }
        if ($changed.Count) {
            $Scan.DryRun = $false
            if ($KeepPolicy) { $Scan.KeepPolicy = $KeepPolicy }
        }
        # Refresh each affected group once. Retain the original entries for
        # reconciliation, but exclude removed copies from the remaining bytes.
        foreach ($group in $changed.Values) {
            $active = @(Get-DedupActiveEntry -Group $group -ProtectedPaths $ProtectedPaths)
            $remaining = ConvertTo-DedupGroup -Entries $active -Id $group.Id -KeepPolicy $Scan.KeepPolicy
            $Scan.Statistics.RecoverableBytes += $remaining.RecoverableBytes - $group.RecoverableBytes
            if ($active.Count -eq 1) { $Scan.Statistics.DuplicateGroups-- }
            foreach ($name in 'Kind','Survivor','RecoverableBytes','PotentialLocalBytes','PotentialDriveBytes') {
                $group.$name = $remaining.$name
            }
        }
        $snapshotPath = $null
        $snapshotError = $null
        if ($PersistScan -and $results.Count) {
            try {
                $candidate = Join-Path (Get-DedupStateDirectory $StateDirectory) 'last_scan_v3.json'
                Write-DedupJsonAtomic -Path $candidate -Value $Scan
                $snapshotPath = $candidate
            }
            catch { $snapshotError = $_.Exception.Message }
        }
        return [pscustomobject]@{
            DryRun = $false; Plan = $Plan; Results = @($results.ToArray()); WalPath = $wal.Path
            ScanSnapshotPath = $snapshotPath; ScanSnapshotError = $snapshotError
        }
    }
    catch {
        if ($wal -and [IO.File]::Exists([DedupMaster.Native.DedupNativeV3]::LongPath($wal.Path))) {
            $failure = [InvalidOperationException]::new("$($_.Exception.Message) Recovery journal: $($wal.Path)", $_.Exception)
            $failure.Data['DedupWalPath'] = $wal.Path
            throw $failure
        }
        throw
    }
    finally {
        if ($memo.Lease) { $memo.Lease.Dispose() }
        $gate.ReleaseMutex()
        $gate.Dispose()
    }
}
