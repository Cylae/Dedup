BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../DedupMasterPro.psd1') -Force
    $script:utf8 = [Text.UTF8Encoding]::new($false, $true)

    function New-DuplicateFixture {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The fixture only writes contained test inputs under Pester TestDrive.')]
        param([string]$Root, [switch]$LongPath, [switch]$Third)

        $directory = Join-Path $Root ([guid]::NewGuid().ToString('N'))
        if ($LongPath) {
            $directory = [IO.Path]::Combine($directory, ('a' * 95), ('b' * 95))
        }
        [void][IO.Directory]::CreateDirectory([DedupMaster.Native.DedupNativeV3]::LongPath($directory))
        $first = Join-Path $directory 'a.bin'
        $second = Join-Path $directory 'b.bin'
        [IO.File]::WriteAllText([DedupMaster.Native.DedupNativeV3]::LongPath($first), 'content checksum proof', $script:utf8)
        [IO.File]::WriteAllText([DedupMaster.Native.DedupNativeV3]::LongPath($second), 'content checksum proof', $script:utf8)
        $files = @($first, $second)
        if ($Third) {
            $thirdPath = Join-Path $directory 'c.bin'
            [IO.File]::WriteAllText([DedupMaster.Native.DedupNativeV3]::LongPath($thirdPath), 'content checksum proof', $script:utf8)
            $files += $thirdPath
        }
        return [pscustomobject]@{ Directory = $directory; Files = $files }
    }
}

Describe 'Guarded duplicate actions on NTFS' {
    BeforeEach {
        # Redirect only the location. All volume, path, hash, handle and WAL checks run unchanged.
        Mock Get-DedupQuarantineRoot -ModuleName DedupMasterPro { Join-Path $TestDrive '_DedupMaster_Quarantine' }
    }
    It 'keeps an unrequested preflight entirely in memory and rejects a missing live token before export' {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $state = Join-Path $fixture.Directory 'state'
        $reports = Join-Path $fixture.Directory 'reports'
        $params = @{ LocalPaths = $fixture.Directory; StateDirectory = $state; MinSizeMB = 0; AutoStrategy = 'QuarantineOnly' }
        $result = Invoke-DedupAutoPilot @params
        $result.Plan.Count | Should -Be 1
        $result.PlanPath | Should -BeNullOrEmpty
        { Invoke-DedupAutoPilot @params -Live -OutputDir $reports } | Should -Throw '*SAFETY_ABORT*'
        $state | Should -Not -Exist
        $reports | Should -Not -Exist
    }

    It 'preserves saved protections with additional CLI roots even for a scan created before the configuration' {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $state = Join-Path $fixture.Directory 'state'
        $scan = Invoke-DedupScan -LocalPaths $fixture.Directory -StateDirectory $state -MinSizeMB 0
        $null = Invoke-DedupMaster -Mode Configure -StateDirectory $state -ProtectedPaths $fixture.Files[0] -Live -ExecutionToken EXECUTE
        $params = @{ StateDirectory = $state; Scan = $scan; OutputDir = $TestDrive; Live = $true; ExecutionToken = 'EXECUTE' }
        $outcome = Invoke-DedupAutoPilot @params -AutoStrategy QuarantineOnly -ProtectedPaths $fixture.Files[1]
        $outcome.Plan.Count | Should -Be 0
        $outcome.WalPath | Should -BeNullOrEmpty
        (Invoke-DedupAutoPilot @params -AutoStrategy HardlinkOnly).Plan.Count | Should -Be 0
        foreach ($file in $fixture.Files) {
            [DedupMaster.Native.DedupNativeV3]::GetIdentity($file).NumberOfLinks | Should -Be 1
        }
    }

    It 'aborts on a locked <End> with no mutation' -ForEach @(@{ End = 'survivor' }, @{ End = 'target' }) {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $scan = Invoke-DedupScan -LocalPaths $fixture.Directory -MinSizeMB 0 -StateDirectory $TestDrive
        $survivor = $scan.Groups[0].Survivor.FullPath
        $locked = if ($End -eq 'survivor') { $survivor } else { $fixture.Files | Where-Object { $_ -ne $survivor } }
        $stream = [IO.File]::Open($locked, 'Open', 'ReadWrite', 'ReadWrite')
        try {
            { Invoke-DedupAutoPilot -Scan $scan -AutoStrategy QuarantineOnly -OutputDir $TestDrive -StateDirectory $TestDrive -Live -ExecutionToken EXECUTE } |
                Should -Throw '*SAFETY_ABORT_DRIFT*'
        } finally { $stream.Dispose() }
        foreach ($file in $fixture.Files) { $file | Should -Exist }
    }

    It 'moves a complete peer set only by opt-in and restores both names to the same inode' {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $peer = Join-Path $fixture.Directory 'peer.bin'
        $null = New-Item -ItemType HardLink -Path $peer -Target $fixture.Files[1]
        $scan = Invoke-DedupScan -LocalPaths $fixture.Directory -ProtectedPaths $fixture.Files[0] -MinSizeMB 0 -StateDirectory $TestDrive
        $params = @{ Scan = $scan; AutoStrategy = 'QuarantineOnly'; OutputDir = $TestDrive; StateDirectory = $TestDrive }
        (Invoke-DedupAutoPilot @params).Plan.Count | Should -Be 0
        $result = Invoke-DedupAutoPilot @params -AllowPeerRemoval -Live -ExecutionToken EXECUTE
        $result.Plan.Count | Should -Be 1
        $result.Plan[0].PeerCount | Should -Be 2
        $result.Plan[0].PotentialReclaimableBytes | Should -Be 22
        $result.Plan[0].HardlinkReclaimableLogicalBytes | Should -Be 0
        $result.Results.Count | Should -Be 2
        $fixture.Files[0] | Should -Exist
        $fixture.Files[1] | Should -Not -Exist
        $peer | Should -Not -Exist
        $restored = @(Restore-DedupQuarantine -ManifestPath $result.WalPath -StateDirectory $TestDrive -Live -ExecutionToken RESTORE)
        @($restored | Where-Object Status -EQ Restored).Count | Should -Be 2
        [DedupMaster.Native.DedupNativeV3]::GetIdentity($peer).InodeKey |
            Should -BeExactly ([DedupMaster.Native.DedupNativeV3]::GetIdentity($fixture.Files[1]).InodeKey)
    }

    It 'refuses a stale scan whose proposed survivor would be replaced by the batch snapshot' {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $state = $fixture.Directory
        $survivor = Join-Path $state 'last_scan_v3.json'
        [IO.File]::Move($fixture.Files[0], $survivor)
        $scan = Invoke-DedupScan -LocalPaths $fixture.Directory -MinSizeMB 0 -StateDirectory $TestDrive -ProtectedPaths $survivor
        { Invoke-DedupAutoPilot -Scan $scan -AutoStrategy QuarantineOnly -StateDirectory $state -OutputDir $TestDrive -Live -ExecutionToken EXECUTE } |
            Should -Throw '*SAFETY_ABORT*operational file*'
        $fixture.Files[1] | Should -Exist
        [IO.File]::ReadAllText($survivor) | Should -BeExactly 'content checksum proof'
    }

    It 'requires OVERRIDE in live review and rejects tampered quarantine bytes during undo' {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $state = Join-Path $fixture.Directory 'state'
        $protected = $fixture.Files[1]
        # Reject the first lookalike token, then perform a separately approved review.
        $responses = [Collections.Generic.Queue[string]]::new([string[]]@(
            'l', 'LIVE', '2', '', '1', 'k 1', ('OVER' + [char]173 + 'RIDE'), 'k 1', 'OVERRIDE', 'EXECUTE', 'q'
        ))
        Mock Read-Host -ModuleName DedupMasterPro {
            if ($responses.Count) { $responses.Dequeue() } else { 'q' }
        }
        Mock Show-DedupConsoleDashboard -ModuleName DedupMasterPro {}
        $launcher = Join-Path $PSScriptRoot '../DedupMaster.ps1'
        & $launcher -Mode Menu -LocalPaths $fixture.Directory -MinSizeMB 0 -ProtectedPaths $protected -StateDirectory $state 6>$null
        $responses.Count | Should -Be 0
        Should -Invoke Read-Host -ModuleName DedupMasterPro -Times 2 -Exactly -ParameterFilter { $Prompt -like '*OVERRIDE*' }
        $protected | Should -Not -Exist
        $snapshot = Get-Content -LiteralPath (Join-Path $state 'last_scan_v3.json') -Raw | ConvertFrom-Json
        $snapshot.Groups[0].Survivor.FullPath | Should -BeExactly $fixture.Files[0]
        $manifest = @(Restore-DedupQuarantine -StateDirectory $state -List)
        $manifest.Count | Should -Be 1
        $options = @{ ManifestPath = $manifest[0].FullName; StateDirectory = $state }
        $preview = Restore-DedupQuarantine @options
        $preview.Status | Should -Be 'Ready'
        $bytes = [IO.File]::ReadAllBytes($preview.QuarantinePath)
        $bytes[1] = $bytes[1] -bxor 1
        [IO.File]::WriteAllBytes($preview.QuarantinePath, $bytes)
        $outcome = Restore-DedupQuarantine @options -Live -ExecutionToken RESTORE
        $outcome.Status | Should -Be 'Rejected'
        $outcome.Reason | Should -Match 'checksum'
        $protected | Should -Not -Exist
        [IO.File]::Exists($preview.QuarantinePath) | Should -BeTrue
        [IO.File]::ReadAllText($fixture.Files[0]) | Should -BeExactly 'content checksum proof'
    }

    It 'writes dry-run preflight without changing targets, scan flags or operational state' {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $state = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $scan = Invoke-DedupScan -LocalPaths $fixture.Directory -MinSizeMB 0 -StateDirectory $state
        $result = Invoke-DedupAutoPilot -Scan $scan -AutoStrategy QuarantineOnly -OutputDir $TestDrive -StateDirectory $state
        $result.DryRun | Should -BeTrue
        $result.Plan.Count | Should -Be 1
        $result.PlanPath | Should -Exist
        $result.Results.Count | Should -Be 0
        $scan.Groups[0].Entries.Deleted | Should -Not -Contain $true
        $state | Should -Not -Exist
        foreach ($file in $fixture.Files) { $file | Should -Exist }
        { Invoke-DedupAutoPilot -Scan $scan -AutoStrategy QuarantineOnly -OutputDir $TestDrive -StateDirectory $state -Live } |
            Should -Throw '*SAFETY_ABORT*'
        foreach ($file in $fixture.Files) { $file | Should -Exist }
    }

    It 'rejects a last-survivor plan even with an explicit execution token' {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $scan = Invoke-DedupScan -LocalPaths $fixture.Directory -MinSizeMB 0 -StateDirectory $TestDrive
        $last = $scan.Groups[0].Survivor
        $fake = [pscustomobject]@{
            GroupId = $scan.Groups[0].Id; Action = 'QuarantineLocal'; TargetPath = $last.FullPath; SurvivorPath = $last.FullPath
            TargetSource = 'Local'; SurvivorSource = 'Local'
        }
        InModuleScope DedupMasterPro -Parameters @{ Scan = $scan; Row = $fake; State = $TestDrive } {
            { Invoke-DedupActionBatch -Scan $Scan -Plan @($Row) -Live -ExecutionToken EXECUTE -StateDirectory $State } |
                Should -Throw '*SAFETY_ABORT*'
        }
        foreach ($file in $fixture.Files) { $file | Should -Exist }
    }

    It 'honors WhatIf without requiring a token or writing a preflight file' {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $state = Join-Path $fixture.Directory 'state'
        $output = Join-Path $fixture.Directory 'reports'
        $result = Invoke-DedupAutoPilot -LocalPaths $fixture.Directory -MinSizeMB 0 -AutoStrategy QuarantineOnly -OutputDir $output -StateDirectory $state -Live -WhatIf
        $result.DryRun | Should -BeTrue
        $result.Plan.Count | Should -Be 1
        $result.PlanPath | Should -BeNullOrEmpty
        $output | Should -Not -Exist
        $state | Should -Not -Exist
        foreach ($file in $fixture.Files) { $file | Should -Exist }
    }

    It 'uses the current protected path list when planning from an existing scan' {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $scan = Invoke-DedupScan -LocalPaths $fixture.Directory -MinSizeMB 0 -StateDirectory $TestDrive
        $priorSurvivor = $scan.Groups[0].Survivor.FullPath
        $protected = $scan.Groups[0].Entries | Where-Object FullPath -NE $priorSurvivor
        $result = Invoke-DedupAutoPilot -Scan $scan -AutoStrategy QuarantineOnly -ProtectedPaths $protected.FullPath -OutputDir $TestDrive -StateDirectory $TestDrive
        $result.Plan.Count | Should -Be 1
        $result.Plan[0].SurvivorPath | Should -Be $protected.FullPath
        $result.Plan[0].TargetPath | Should -Be $priorSurvivor
        $protected.IsProtected | Should -BeFalse
    }

    It 'plans zero-byte duplicates only when IncludeEmpty is set' {
        $fixture = New-DuplicateFixture -Root $TestDrive
        foreach ($file in $fixture.Files) { [IO.File]::WriteAllBytes($file, [byte[]]@()) }
        $state = Join-Path $fixture.Directory 'state'
        $launcher = Join-Path $PSScriptRoot '../DedupMaster.ps1'
        $options = @{
            AutoMode = $true; AutoStrategy = 'QuarantineOnly'; LocalPaths = $fixture.Directory
            StateDirectory = $state; MinSizeMB = 0; WhatIf = $true
        }

        (& $launcher @options).Plan.Count | Should -Be 0
        $preview = & $launcher @options -IncludeEmpty
        $preview.Plan.Count | Should -Be 1
        $preview.Plan[0].SizeBytes | Should -Be 0
        $preview.PlanPath | Should -BeNullOrEmpty
        $state | Should -Not -Exist
        foreach ($file in $fixture.Files) { $file | Should -Exist }
    }

    It 'provides the recovery journal when a live batch partially commits' {
        $fixture = New-DuplicateFixture -Root $TestDrive -Third
        $scan = Invoke-DedupScan -LocalPaths $fixture.Directory -MinSizeMB 0 -StateDirectory $TestDrive
        $preflight = Invoke-DedupAutoPilot -Scan $scan -AutoStrategy QuarantineOnly -OutputDir $TestDrive -StateDirectory $TestDrive
        [IO.File]::WriteAllText($preflight.Plan[1].TargetPath, 'now different', $script:utf8)
        $failure = $null
        try {
            $null = Invoke-DedupAutoPilot -Scan $scan -AutoStrategy QuarantineOnly -OutputDir $TestDrive -StateDirectory $TestDrive -Live -ExecutionToken EXECUTE
        } catch { $failure = $_.Exception }
        $failure.Message | Should -Match 'SAFETY_ABORT_DRIFT.*Recovery journal:'
        $journal = $failure.Data['DedupWalPath']
        $journal | Should -Exist
        $preflight.Plan[0].TargetPath | Should -Not -Exist
        $preflight.Plan[1].TargetPath | Should -Exist
        (Restore-DedupQuarantine -ManifestPath $journal -StateDirectory $TestDrive -Live -ExecutionToken RESTORE).Status |
            Should -Be 'Restored'
    }

    It 'refuses a second hardlink peer added after the PowerShell preflight' {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $scan = Invoke-DedupScan -LocalPaths $fixture.Directory -MinSizeMB 0 -StateDirectory $TestDrive
        $survivor = $scan.Groups[0].Survivor
        $target = $scan.Groups[0].Entries | Where-Object FullPath -NE $survivor.FullPath
        $peer = Join-Path $fixture.Directory 'new-peer.bin'
        $null = New-Item -ItemType HardLink -Path $peer -Target $survivor.FullPath
        $backup = Join-Path $fixture.Directory 'backup.bin'
        {
            [DedupMaster.Native.DedupNativeV3]::ReplaceWithHardlinkAtomic(
                $target.FullPath, $survivor.FullPath, $backup, $target.SHA256, $target.InodeKey, $survivor.InodeKey,
                [string[]]$survivor.PeerPaths
            )
        } | Should -Throw '*SAFETY_ABORT_DRIFT*Hardlink peers changed*'
        $backup | Should -Not -Exist
        [DedupMaster.Native.DedupNativeV3]::GetIdentity($target.FullPath).InodeKey | Should -Be $target.InodeKey
    }

    It 'aborts after <Changed> digest drift even when byte count and mtime are unchanged' -ForEach @(
        @{ Changed = 'survivor' }, @{ Changed = 'target' }
    ) {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $scan = Invoke-DedupScan -LocalPaths $fixture.Directory -MinSizeMB 0 -StateDirectory $TestDrive
        $original = $scan.Groups[0].Survivor.FullPath
        $duplicate = @($fixture.Files | Where-Object { $_ -ne $original })[0]
        $file = if ($Changed -eq 'survivor') { $original } else { $duplicate }
        $modified = [IO.File]::GetLastWriteTimeUtc($file)
        $bytes = [IO.File]::ReadAllBytes($file)
        $bytes[0] = $bytes[0] -bxor 1
        [IO.File]::WriteAllBytes($file, $bytes)
        [IO.File]::SetLastWriteTimeUtc($file, $modified)
        { Invoke-DedupAutoPilot -Scan $scan -AutoStrategy QuarantineOnly -OutputDir $TestDrive -StateDirectory $TestDrive -Live -ExecutionToken EXECUTE } |
            Should -Throw '*SAFETY_ABORT_DRIFT*'
        $original | Should -Exist
        $duplicate | Should -Exist
        $scan.Groups[0].Entries.Deleted | Should -Not -Contain $true
    }

    It 'hardlinks multiple independent targets while retaining correct canonical peer evidence' {
        $fixture = New-DuplicateFixture -Root $TestDrive -Third
        $scan = Invoke-DedupScan -LocalPaths $fixture.Directory -MinSizeMB 0 -StateDirectory $TestDrive
        $result = Invoke-DedupAutoPilot -Scan $scan -AutoStrategy HardlinkOnly -OutputDir $TestDrive -StateDirectory $TestDrive -Live -ExecutionToken EXECUTE
        $result.Results.Count | Should -Be 2
        $result.ScanSnapshotPath | Should -Exist
        $persisted = Get-Content -Raw -LiteralPath $result.ScanSnapshotPath | ConvertFrom-Json
        @($persisted.Groups[0].Entries | Where-Object Deleted).Count | Should -Be 2
        $persisted.DryRun | Should -BeFalse
        $persisted.Statistics.DuplicateGroups | Should -Be 0
        $persisted.Statistics.RecoverableBytes | Should -Be 0
        $persisted.Groups[0].RecoverableBytes | Should -Be 0
        $persisted.Groups[0].Survivor.Deleted | Should -BeFalse
        $persisted.Groups[0].Survivor.LinkCount | Should -Be 3
        $proof = @($fixture.Files | ForEach-Object { [DedupMaster.Native.DedupNativeV3]::GetIdentity($_) })
        @($proof.InodeKey | Select-Object -Unique).Count | Should -Be 1
        $proof[0].NumberOfLinks | Should -Be 3
    }

    It 'indexes, hashes, quarantines and restores a path longer than 265 characters' {
        $fixture = New-DuplicateFixture -Root $TestDrive -LongPath
        $fixture.Files[0].Length | Should -BeGreaterThan 265
        $scan = Invoke-DedupScan -LocalPaths $fixture.Directory -MinSizeMB 0 -StateDirectory $TestDrive
        $scan.Groups.Count | Should -Be 1
        $result = Invoke-DedupAutoPilot -Scan $scan -AutoStrategy QuarantineOnly -OutputDir $TestDrive -StateDirectory $TestDrive -Live -ExecutionToken EXECUTE -LocalDeleteMode RecycleBin
        $record = $result.Results[0]
        $record.FallbackReason | Should -Match '255 characters'
        [IO.File]::Exists($record.SourcePath) | Should -BeFalse
        [IO.File]::Exists($record.QuarantinePath) | Should -BeTrue
        (Restore-DedupQuarantine -ManifestPath $result.WalPath -StateDirectory $TestDrive).Status | Should -Be 'Ready'
        (Restore-DedupQuarantine -ManifestPath $result.WalPath -StateDirectory $TestDrive -Live -WhatIf).Status | Should -Be 'Ready'
        [IO.File]::Exists($record.SourcePath) | Should -BeFalse
        (Restore-DedupQuarantine -ManifestPath $result.WalPath -StateDirectory $TestDrive -Live -ExecutionToken RESTORE).Status | Should -Be 'Restored'
        [IO.File]::ReadAllText($record.SourcePath, $script:utf8) | Should -BeExactly 'content checksum proof'
    }

    It 'falls back to quarantine at a configured Recycle Bin byte threshold' {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $scan = Invoke-DedupScan -LocalPaths $fixture.Directory -MinSizeMB 0 -StateDirectory $TestDrive
        $result = InModuleScope DedupMasterPro -Parameters @{ Scan = $scan; State = $TestDrive } {
            $plan = @(Get-DedupActionPlan -Scan $Scan -Strategy QuarantineOnly)
            Invoke-DedupActionBatch -Scan $Scan -Plan $plan -Live -ExecutionToken EXECUTE -StateDirectory $State -LocalDeleteMode RecycleBin -RecycleMaxBytes 1
        }
        $result.Results[0].FallbackReason | Should -Match 'threshold \(1 bytes\)'
        (Restore-DedupQuarantine -ManifestPath $result.WalPath -StateDirectory $TestDrive -Live -ExecutionToken RESTORE).Status |
            Should -Be 'Restored'
    }

    It 'restores committed and crash-interrupted entries without overwriting a collision' {
        $fixture = New-DuplicateFixture -Root $TestDrive -Third
        $scan = Invoke-DedupScan -LocalPaths $fixture.Directory -MinSizeMB 0 -StateDirectory $TestDrive
        $isolatedState = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $test = InModuleScope DedupMasterPro -Parameters @{ Scan = $scan; State = $isolatedState } {
            $plan = @(Get-DedupActionPlan -Scan $Scan -Strategy QuarantineOnly)
            $executed = Invoke-DedupActionBatch -Scan $Scan -Plan @($plan[0]) -Live -ExecutionToken EXECUTE -StateDirectory $State
            $entry = @($Scan.Groups[0].Entries | Where-Object FullPath -EQ $plan[1].TargetPath)[0]
            $stamp = [IO.Path]::GetFileNameWithoutExtension($executed.WalPath).Substring('manifest_'.Length)
            $quarantine = Get-DedupQuarantinePath -Path $entry.FullPath -SessionStamp $stamp
            $intent = [ordered]@{
                OperationId = [guid]::NewGuid().ToString(); Action = 'QuarantineLocal'; Phase = 'INTENT'
                SourcePath = $entry.FullPath; QuarantinePath = $quarantine; SizeBytes = $entry.SizeBytes; SHA256 = $entry.SHA256
            }
            Add-DedupWalRecord -Path $executed.WalPath -Record $intent
            New-DedupSafeDirectory -Path ([IO.Path]::GetDirectoryName($quarantine))
            [DedupMaster.Native.DedupNativeV3]::MoveVerifiedFile($entry.FullPath, $quarantine, $entry.SHA256, $entry.InodeKey)
            [IO.File]::AppendAllText($executed.WalPath, '{"Phase":', [Text.UTF8Encoding]::new($false, $true))
            [pscustomobject]@{ Batch = $executed; Interrupted = $intent }
        }
        [IO.File]::WriteAllText($test.Interrupted.SourcePath, 'collision bytes', $script:utf8)
        $preview = @(Restore-DedupQuarantine -ManifestPath $test.Batch.WalPath -StateDirectory $isolatedState)
        $preview.Status | Should -Contain 'Collision'
        $preview.Status | Should -Contain 'Ready'
        [IO.File]::ReadAllText($test.Interrupted.SourcePath, $script:utf8) | Should -BeExactly 'collision bytes'
        [IO.File]::Delete($test.Interrupted.SourcePath)
        $restored = @(Restore-DedupQuarantine -ManifestPath $test.Batch.WalPath -StateDirectory $isolatedState -Live -ExecutionToken RESTORE)
        $restored.Count | Should -Be 2
        $restored.OriginalPhase | Should -Contain 'INTENT'
        $restored.OriginalPhase | Should -Contain 'COMMITTED'
        @($restored | Where-Object Status -EQ 'Restored').Count | Should -Be 2
        foreach ($file in $fixture.Files) {
            [IO.File]::ReadAllText($file, $script:utf8) | Should -BeExactly 'content checksum proof'
        }
    }

    It 'restores one staged file to an alternate path without touching its occupied original' {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $state = Join-Path $fixture.Directory 'state'
        $batch = Invoke-DedupAutoPilot -AutoStrategy QuarantineOnly -LocalPaths $fixture.Directory -MinSizeMB 0 `
            -StateDirectory $state -OutputDir $TestDrive -Live -ExecutionToken EXECUTE
        $record = $batch.Results[0]
        [IO.File]::WriteAllText($record.SourcePath, 'new file at the original path', $script:utf8)
        $launcher = Join-Path $PSScriptRoot '../DedupMaster.ps1'
        $options = @{ Mode = 'Restore'; StateDirectory = $state; ManifestPath = $batch.WalPath; OperationId = $record.OperationId }
        $destination = Join-Path $fixture.Directory 'recovered/duplicate.bin'
        $parent = Split-Path -Parent $destination

        { Restore-DedupQuarantine -ManifestPath $batch.WalPath -StateDirectory $state -RestorePath $destination } |
            Should -Throw '*requires a manifest and one nonempty OperationId*'
        (& $launcher @options).Status | Should -Be 'Collision'
        $unsafe = & $launcher @options -RestorePath $record.QuarantinePath
        $unsafe.Status | Should -Be 'Rejected'
        $unsafe.Reason | Should -Match 'outside quarantine'
        $preview = & $launcher @options -RestorePath $destination -Live -WhatIf
        $preview.Status | Should -Be 'Ready'
        $preview.SourcePath | Should -BeExactly $record.SourcePath
        $preview.DestinationPath | Should -BeExactly $destination
        $parent | Should -Not -Exist
        $record.QuarantinePath | Should -Exist

        [void][IO.Directory]::CreateDirectory($parent)
        [IO.File]::WriteAllText($destination, 'occupied alternate', $script:utf8)
        (& $launcher @options -RestorePath $destination -Live -ExecutionToken RESTORE).Status | Should -Be 'Collision'
        [IO.File]::ReadAllText($destination, $script:utf8) | Should -BeExactly 'occupied alternate'
        [IO.File]::Delete($destination)

        $restored = & $launcher @options -RestorePath $destination -Live -ExecutionToken RESTORE
        $restored.Status | Should -Be 'Restored'
        [IO.File]::ReadAllText($destination, $script:utf8) | Should -BeExactly 'content checksum proof'
        [IO.File]::ReadAllText($record.SourcePath, $script:utf8) | Should -BeExactly 'new file at the original path'
        $record.QuarantinePath | Should -Not -Exist
        $journal = @(Get-Content -LiteralPath $restored.WalPath | ConvertFrom-Json)
        ($journal.Phase -join ',') | Should -BeExactly 'INTENT,COMMITTED'
        $journal[1].OriginalOperationId | Should -BeExactly $record.OperationId
        $journal[1].OriginalPath | Should -BeExactly $record.SourcePath
        $journal[1].TargetPath | Should -BeExactly $destination
    }

    It 'recovers an interrupted hardlink swap from its verified sibling backup to <Location>' -TestCases @(
        @{ Location = 'its original path'; UseAlternate = $false }
        @{ Location = 'an alternate path'; UseAlternate = $true }
    ) {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $source = $fixture.Files[0]
        $backup = "$source.dedup_bak_$([guid]::NewGuid().ToString('N'))"
        $operation = [guid]::NewGuid()
        $evidence = [DedupMaster.Native.DedupNativeV3]::HashFile($source, $false)
        $wal = InModuleScope DedupMasterPro -Parameters @{
            State = $TestDrive; Target = $source; Backup = $backup; Evidence = $evidence; Operation = $operation
        } {
            $journal = New-DedupWal -StateDirectory $State
            Add-DedupWalRecord -Path $journal.Path -Record ([ordered]@{
                OperationId = $Operation.ToString(); Action = 'HardlinkLocal'; Phase = 'INTENT'
                SourcePath = $Target; BackupPath = $Backup; SizeBytes = $Evidence.Identity.SizeBytes
                SHA256 = $Evidence.SHA256; InodeKey = $Evidence.Identity.InodeKey
            })
            [DedupMaster.Native.DedupNativeV3]::MoveVerifiedFile($Target, $Backup, $Evidence.SHA256, $Evidence.Identity.InodeKey)
            $journal
        }
        $source | Should -Not -Exist
        $backup | Should -Exist
        $options = @{ ManifestPath = $wal.Path; StateDirectory = $TestDrive; Live = $true; ExecutionToken = 'RESTORE' }
        $restoredPath = $source
        $junctionTarget = $null
        if ($UseAlternate) {
            $restoredPath = Join-Path $fixture.Directory 'recovered-backup.bin'
            $options.RestorePath = $restoredPath
            $options.OperationId = $operation
            $junctionTarget = Join-Path $fixture.Directory 'junction-target'
            [void][IO.Directory]::CreateDirectory($junctionTarget)
            [void](New-Item -ItemType Junction -Path $source -Target $junctionTarget)
        }
        try {
            (Restore-DedupQuarantine @options).Status | Should -Be 'Restored'
            [DedupMaster.Native.DedupNativeV3]::GetIdentity($restoredPath).InodeKey | Should -BeExactly $evidence.Identity.InodeKey
            if ($UseAlternate) { (Get-Item -LiteralPath $source).LinkType | Should -BeExactly 'Junction' }
            $backup | Should -Not -Exist
        } finally {
            if ($junctionTarget) { [IO.Directory]::Delete($source) }
        }
    }
}

Describe 'Verified migration and rollback' {
    BeforeEach {
        Mock Get-DedupQuarantineRoot -ModuleName DedupMasterPro { Join-Path $TestDrive '_DedupMaster_Quarantine' }
    }
    It 'does not copy into a destination created by another writer during preflight' {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $destination = Join-Path $TestDrive 'newly-occupied'
        Mock New-DedupSafeDirectory -ModuleName DedupMasterPro {
            $occupied = Join-Path $Path 'newly-occupied'
            [void][IO.Directory]::CreateDirectory($occupied)
            [IO.File]::WriteAllText((Join-Path $occupied 'concurrent.txt'), 'leave this here')
        }
        Mock Invoke-DedupRobocopy -ModuleName DedupMasterPro { throw 'Unexpected Robocopy call.' }
        {
            Invoke-SafeFolderMigration -SourcePath $fixture.Directory -DestinationPath $destination -StateDirectory $TestDrive -Live -ExecutionToken MIGRATE
        } | Should -Throw '*SAFETY_ABORT_DRIFT*occupied*'
        Should -Invoke Invoke-DedupRobocopy -ModuleName DedupMasterPro -Times 0
        [IO.File]::ReadAllText((Join-Path $destination 'concurrent.txt')) | Should -BeExactly 'leave this here'
        $fixture.Directory | Should -Exist
    }

    It 'honors WhatIf and refuses a destination inside a protected tree' {
        $fixture = New-DuplicateFixture -Root $TestDrive
        $state = Join-Path $TestDrive 'migration-state'
        $protected = Join-Path $TestDrive 'protected'
        $destination = Join-Path $protected 'new'
        (Invoke-SafeFolderMigration -SourcePath $fixture.Directory -DestinationPath $destination -StateDirectory $state -Live -WhatIf).DryRun |
            Should -BeTrue
        $protected | Should -Not -Exist
        $state | Should -Not -Exist
        {
            Invoke-SafeFolderMigration -SourcePath $fixture.Directory -DestinationPath $destination -ProtectedPaths $protected -StateDirectory $state
        } | Should -Throw '*Migration destination intersects protected path*'
    }

    It 'runs Robocopy, ignores a junction, verifies all files and restores the source tree' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $source = Join-Path $root 'original'
        $destination = Join-Path $root 'copy'
        $external = Join-Path $root 'external'
        [void][IO.Directory]::CreateDirectory((Join-Path $source 'empty-folder'))
        [void][IO.Directory]::CreateDirectory($external)
        [IO.File]::WriteAllText((Join-Path $source 'evidence.bin'), 'migration proof', $script:utf8)
        [IO.File]::WriteAllText((Join-Path $external 'excluded.bin'), 'outside source', $script:utf8)
        [void](New-Item -ItemType Junction -Path (Join-Path $source 'junction') -Target $external)
        $result = Invoke-SafeFolderMigration -SourcePath $source -DestinationPath $destination -StateDirectory $root -Live -ExecutionToken MIGRATE
        $result.DryRun | Should -BeFalse
        $result.ExcludedJunctions | Should -Contain 'junction'
        $result.FileCount | Should -Be 1
        $result.RobocopyExitCode | Should -BeLessThan 8
        (Join-Path $destination 'junction') | Should -Not -Exist
        (Join-Path $destination 'empty-folder') | Should -Exist
        [IO.File]::ReadAllText((Join-Path $destination 'evidence.bin'), $script:utf8) | Should -BeExactly 'migration proof'
        $source | Should -Not -Exist
        (Restore-DedupQuarantine -ManifestPath $result.WalPath -StateDirectory $root -Live -ExecutionToken RESTORE).Status | Should -Be 'Restored'
        (Join-Path $source 'junction') | Should -Exist
    }

    It 'detects one byte of corruption introduced after real Robocopy and leaves the source in place' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $source = Join-Path $root 'original'
        $destination = Join-Path $root 'copy'
        [void][IO.Directory]::CreateDirectory($source)
        $sourceFile = Join-Path $source 'evidence.bin'
        [IO.File]::WriteAllText($sourceFile, 'migration proof', $script:utf8)
        Mock Invoke-DedupRobocopy -ModuleName DedupMasterPro {
            $arguments = @($Source, $Destination, '/E', '/XJ', '/COPY:DAT', '/DCOPY:T', '/R:2', '/W:2', '/MT:8')
            $null = & ([IO.Path]::Combine($env:SystemRoot, 'System32', 'robocopy.exe')) @arguments
            if ($LASTEXITCODE -ge 8) { throw "Test Robocopy failed with $LASTEXITCODE." }
            $file = [IO.Path]::Combine($Destination, 'evidence.bin')
            $bytes = [IO.File]::ReadAllBytes($file)
            $bytes[0] = $bytes[0] -bxor 1
            [IO.File]::WriteAllBytes($file, $bytes)
            return $LASTEXITCODE
        }
        $failure = $null
        try {
            $null = Invoke-SafeFolderMigration -SourcePath $source -DestinationPath $destination -StateDirectory $root -Live -ExecutionToken MIGRATE
        } catch { $failure = $_.Exception }
        $failure.Message | Should -Match 'SAFETY_ABORT_DRIFT.*Recovery journal:'
        $journal = $failure.Data['DedupWalPath']
        $journal | Should -Exist
        $records = @(Get-Content -LiteralPath $journal | ConvertFrom-Json)
        ($records.Phase -join ',') | Should -BeExactly 'INTENT,ABORTED'
        @($records | Where-Object Action -NE 'MigrateCopy').Count | Should -Be 0
        [IO.File]::ReadAllText($sourceFile, $script:utf8) | Should -BeExactly 'migration proof'
    }
}
