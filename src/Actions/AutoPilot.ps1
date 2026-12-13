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

function Get-DedupActiveEntry {
    param($Group, [string[]]$ProtectedPaths)

    foreach ($entry in $Group.Entries) {
        if ($entry.Deleted) { continue }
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
        [switch]$AllowPeerRemoval
    )

    if ($Strategy -eq 'AuditOnly') { return }
    foreach ($group in @($Scan.Groups | Sort-Object -Stable -Culture en-US -CaseSensitive -Property Id)) {
        $entries = @(Get-DedupActiveEntry -Group $group -ProtectedPaths $ProtectedPaths)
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
        $groups = @{}
        $changed = @{}
        foreach ($group in $Scan.Groups) { $groups.Add([string]$group.Id, $group) }
        $results = [Collections.Generic.List[object]]::new()
        foreach ($row in $Plan) {
            $group = $groups[[string]$row.GroupId]
            if (-not $group) { throw 'SAFETY_ABORT: The plan references an unknown group.' }
            $active = @($group.Entries | Where-Object { -not $_.Deleted })
            $survivors = @($active | Where-Object { Test-DedupEntryPath -Entry $_ -Path $row.SurvivorPath })
            $targets = @($active | Where-Object { Test-DedupEntryPath -Entry $_ -Path $row.TargetPath })
            if ($active.Count -lt 2 -or $survivors.Count -ne 1 -or $targets.Count -ne 1) {
                throw 'SAFETY_ABORT: Removal requires one distinct active target and one verified active survivor.'
            }
            $survivor = $survivors[0]
            $target = $targets[0]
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
            if ($survivor -eq $target -or ($survivor.Source -eq 'Local' -and $target.Source -eq 'Local' -and
                    $survivor.InodeKey -eq $target.InodeKey) -or ($survivor.Source -eq 'Drive' -and
                    $target.Source -eq 'Drive' -and $survivor.DriveId -eq $target.DriveId)) {
                throw 'SAFETY_ABORT: Target and survivor reference the same underlying file.'
            }
            $overrideProtection = [string]::Equals($OverrideToken, 'OVERRIDE', [StringComparison]::Ordinal)
            if (-not $overrideProtection -and (Test-DedupEntryProtection -Entry $target -ProtectedPaths $ProtectedPaths)) {
                throw "SAFETY_ABORT: Protected target '$($target.FullPath)'."
            }
            $algorithm = Get-DedupPairAlgorithm -Survivor $survivor -Target $target
            $action = [string]$row.Action
            if ($action -notin @('QuarantineLocal', 'HardlinkLocal', 'TrashDrive') -or
                ($action -eq 'TrashDrive' -and $target.Source -ne 'Drive') -or
                ($action -ne 'TrashDrive' -and $target.Source -ne 'Local')) {
                throw 'SAFETY_ABORT: The plan action does not match the target.'
            }
            if ($action -eq 'HardlinkLocal' -and (
                    -not (Test-DedupCanHardlink -Survivor $survivor -Target $target) -or
                    (-not $overrideProtection -and (Test-DedupEntryProtection -Entry $survivor -ProtectedPaths $ProtectedPaths)))) {
                throw 'SAFETY_ABORT: The planned hardlink is ineligible or would mutate a protected survivor.'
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

function Export-DedupPlan {
    param([object[]]$Plan, [string]$Strategy, [string]$OutputDir, [string[]]$CloudRoots)

    $directory = Resolve-DedupOutputDirectory -OutputDir $OutputDir -CloudRoots $CloudRoots
    New-DedupSafeDirectory -Path $directory -CloudRoots $CloudRoots
    $stamp = "$(Get-DedupTimestamp)_$([guid]::NewGuid().ToString('N'))"
    $path = Join-Path $directory "Dedup_AutoPlan_${Strategy}_$stamp.csv"
    $columns = 'GroupId,Action,TargetSource,TargetPath,SurvivorSource,SurvivorPath,SizeBytes,PeerCount,PotentialReclaimableBytes,HardlinkReclaimableLogicalBytes'
    $stream = [IO.FileStream]::new([DedupMaster.Native.DedupNativeV3]::LongPath($path), 'CreateNew', 'Write', 'Read', 65536, 'WriteThrough')
    try {
        $writer = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new($false, $true), 65536, $true)
        try {
            if ($Plan.Count) {
                $Plan | ForEach-Object {
                    $display = $_.PSObject.Copy()
                    foreach ($name in 'TargetPath','SurvivorPath','GroupId') {
                        if ($display.$name -match '^[\t\r\n]|^\s*[=+@-]') { $display.$name = "'" + $display.$name }
                    }
                    $display
                } | ConvertTo-Csv -NoTypeInformation | ForEach-Object { $writer.WriteLine($_) }
            } else { $writer.WriteLine($columns) }
            $writer.Flush()
            $stream.Flush($true)
        }
        finally { $writer.Dispose() }
    }
    finally { $stream.Dispose() }
    return $path
}

function Invoke-DedupAutoPilot {
    <#
    .SYNOPSIS
    Export a deterministic duplicate-action plan and optionally execute it.
    .DESCRIPTION
    AuditOnly records an empty action plan. Mutating strategies require Live and the exact EXECUTE token.
    The plan reports logical bytes eligible for removal and identifies each candidate's peer count.
    AllowPeerRemoval permits quarantine of a complete set of in-scope hardlink peers.
    Use IncludeEmpty with MinSizeMB 0 to consider zero-byte files when AutoPilot runs its own scan.
    Use ExportReport with ReportFormat Csv to export the scan report as CSV.
    .EXAMPLE
    Invoke-DedupAutoPilot -AutoStrategy HardlinkOnly -LocalPaths 'D:\Videos' -OutputDir 'C:\Reports'
    .EXAMPLE
    Invoke-DedupAutoPilot -AutoStrategy QuarantineOnly -LocalPaths 'D:\Videos' -Live -ExecutionToken EXECUTE
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        $Scan,
        [Alias('Strategy')][ValidateSet('HardlinkOnly', 'SmartQuarantine', 'SmartTrash', 'QuarantineOnly', 'TrashOnly', 'AuditOnly')][string]$AutoStrategy = 'AuditOnly',
        [string[]]$LocalPaths,
        [string]$DriveRemote,
        [ValidateRange(0.0, 8796093022207.0)][double]$MinSizeMB,
        [switch]$IncludeEmpty,
        [ValidateSet('Newest', 'Oldest', 'LocalFirst', 'DriveFirst', 'ShortestPath')][string]$KeepPolicy,
        [ValidateSet('Quarantine', 'SameDriveQuarantine', 'RecycleBin')][string]$LocalDeleteMode,
        [string[]]$ProtectedPaths,
        [string[]]$ExcludedExtensions,
        [string[]]$CustomCloudExclusions,
        [switch]$ExportReport,
        [string]$OutputDir,
        [string]$StateDirectory,
        [switch]$AllowPeerRemoval,
        [switch]$Live,
        [string]$ExecutionToken,
        [ValidateRange(1, 86400)][int]$DriveTimeoutSeconds,
        [ValidateSet('Json','Csv')][string]$ReportFormat
    )

    $config = Get-DedupConfig -StateDirectory $StateDirectory -CustomCloudExclusions $CustomCloudExclusions
    if (-not $PSBoundParameters.ContainsKey('KeepPolicy')) {
        $KeepPolicy = if ($Scan) { $Scan.KeepPolicy } else { $config.KeepPolicy }
    }
    if (-not $PSBoundParameters.ContainsKey('LocalDeleteMode')) { $LocalDeleteMode = $config.LocalDeleteMode }
    $ProtectedPaths = @($config.ProtectedPaths) + ($ProtectedPaths ?? @())
    $CustomCloudExclusions = @($config.CustomCloudExclusions) + ($CustomCloudExclusions ?? @())
    if ($Scan) {
        $ProtectedPaths += @($Scan.ProtectedPaths)
        $CustomCloudExclusions += @($Scan.CloudRoots)
    }
    $cloudRoots = @(Get-DedupCloudRoots -CustomCloudExclusions $CustomCloudExclusions)
    $StateDirectory = Get-DedupStateDirectory -StateDirectory $StateDirectory -CloudRoots $cloudRoots
    Assert-DedupStateScope -StateDirectory $StateDirectory -CloudRoots $cloudRoots
    $authorized = Confirm-DedupExecution -Live:$Live -ExecutionToken $ExecutionToken -RequiredToken EXECUTE
    $scanReportPath = $null
    if (-not $Scan) {
        $scanArgs = @{
            StateDirectory = $StateDirectory
            KeepPolicy = $KeepPolicy
            ProtectedPaths = $ProtectedPaths
            CustomCloudExclusions = $CustomCloudExclusions
        }
        foreach ($name in @('LocalPaths', 'DriveRemote', 'DriveTimeoutSeconds', 'MinSizeMB', 'IncludeEmpty',
                'ExcludedExtensions', 'ExportReport', 'ReportFormat', 'OutputDir')) {
            if ($PSBoundParameters.ContainsKey($name)) { $scanArgs[$name] = $PSBoundParameters[$name] }
        }
        $Scan = Invoke-DedupScan @scanArgs
        $scanReportPath = $Scan.ReportPath
    }
    $ProtectedPaths = @(Resolve-DedupProtectedPath -ProtectedPaths $ProtectedPaths -CloudRoots $cloudRoots)
    $plan = @(Get-DedupActionPlan -Scan $Scan -Strategy $AutoStrategy -KeepPolicy $KeepPolicy -ProtectedPaths $ProtectedPaths -AllowPeerRemoval:$AllowPeerRemoval)
    $planPath = if (!$WhatIfPreference -and ($authorized -or $ExportReport -or $OutputDir)) {
        Export-DedupPlan -Plan $plan -Strategy $AutoStrategy -OutputDir $OutputDir -CloudRoots $cloudRoots
    }
    $approved = $false
    if ($authorized -and $plan.Count) {
        $approved = $PSCmdlet.ShouldProcess("$($plan.Count) planned duplicate actions", $AutoStrategy)
    }
    $batch = @{
        Scan = $Scan
        Plan = $plan
        Live = $approved
        KeepPolicy = $KeepPolicy
        ExecutionToken = $ExecutionToken
        LocalDeleteMode = $LocalDeleteMode
        ProtectedPaths = $ProtectedPaths
        CustomCloudExclusions = $CustomCloudExclusions
        StateDirectory = $StateDirectory
        AllowPeerRemoval = $AllowPeerRemoval
        PersistScan = $true
    }
    $result = Invoke-DedupActionBatch @batch
    $result | Add-Member -NotePropertyMembers ([ordered]@{
        PlanPath = $planPath
        ScanReportPath = $scanReportPath
    }) -PassThru
}
