BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../DedupMasterPro.psd1') -Force -ErrorAction Stop
}

Describe 'Authorization, path boundaries and exports' {
    It 'honors lowercase protection names and rejects duplicate or case-colliding configuration keys' {
        $state = [IO.Directory]::CreateDirectory((Join-Path $TestDrive 'duplicate-keys')).FullName
        $file = Join-Path $state 'config.json'
        [IO.File]::WriteAllText($file, '{"protectedpaths":["C:/vault"]}')
        (Invoke-DedupMaster -Mode Configure -StateDirectory $state).ProtectedPaths[0] | Should -BeExactly 'C:/vault'
        foreach ($second in 'ProtectedPaths','protectedpaths','Protected\u0050aths') {
            $raw = '{"ProtectedPaths":["C:/vault"],"' + $second + '":[]}'
            [IO.File]::WriteAllText($file, $raw)
            { Invoke-DedupMaster -Mode Configure -StateDirectory $state -Live -ExecutionToken EXECUTE } |
                Should -Throw '*Duplicate configuration key*'
            [IO.File]::ReadAllText($file) | Should -BeExactly $raw
        }
    }

    It 'requires ordinal tokens even when culture-aware comparisons ignore an embedded character' {
        InModuleScope DedupMasterPro {
            foreach ($token in 'EXECUTE','RESTORE','MIGRATE','PURGE') {
                foreach ($invalid in $token.ToLowerInvariant(), ($token + [char]0), $token.Insert(2, [char]173)) {
                    { Confirm-DedupExecution -Live -ExecutionToken $invalid -RequiredToken $token } | Should -Throw '*SAFETY_ABORT*'
                }
                Confirm-DedupExecution -ExecutionToken $token -RequiredToken $token | Should -BeFalse
                Confirm-DedupExecution -Live -ExecutionToken $token -RequiredToken $token | Should -BeTrue
            }
        }
    }

    It 'keeps live mode disabled on a lookalike menu token' {
        $choices = [Collections.Generic.Queue[string]]::new([string[]]@('l', ('LI' + [char]173 + 'VE'), 'q'))
        Mock Read-Host -ModuleName DedupMasterPro { $choices.Dequeue() }
        Mock Show-DedupConsoleDashboard -ModuleName DedupMasterPro {}
        Invoke-DedupMaster -Mode Menu -StateDirectory $TestDrive 6>$null
        Should -Invoke Show-DedupConsoleDashboard -ModuleName DedupMasterPro -Times 2 -Exactly -ParameterFilter { !$Live }
    }

    It 'restores caller encoding on startup failure and exposes only the public module surface' {
        $expected = 'Invoke-DedupMaster','Invoke-StorageAudit','Invoke-DedupScan','Invoke-DedupAutoPilot',
            'Restore-DedupQuarantine','Invoke-SafeFolderMigration','Invoke-DriveFsCacheTool'
        $actual = @(Get-Command -Module DedupMasterPro | ForEach-Object Name)
        Compare-Object $actual $expected | Should -BeNullOrEmpty
        $before = [Console]::InputEncoding.CodePage, [Console]::OutputEncoding.CodePage, $OutputEncoding.CodePage
        { Invoke-DedupMaster -AutoMode -Mode Migrate } | Should -Throw '*AutoMode*'
        $after = [Console]::InputEncoding.CodePage, [Console]::OutputEncoding.CodePage, $OutputEncoding.CodePage
        ($after -join ',') | Should -BeExactly ($before -join ',')
    }

    It 'resolves a real drive quarantine path without creating it and refuses recursive staging' {
        InModuleScope DedupMasterPro -Parameters @{ Sandbox = $TestDrive } {
            $drive = [IO.Path]::GetPathRoot($Sandbox)
            $path = Join-Path $drive 'archive/item.bin'
            $expected = Join-Path $drive '_DedupMaster_Quarantine/session/archive/item.bin'
            Get-DedupQuarantinePath -Path $path -SessionStamp session -VolumeRoot $drive | Should -BeExactly $expected
            { Get-DedupQuarantinePath -Path $expected -SessionStamp session -VolumeRoot $drive } | Should -Throw '*SAFETY_ABORT*'
            { Normalize-DedupPath '\\?\GLOBALROOT\Device\HarddiskVolume1\temp' } | Should -Throw '*device path*'
            Test-DedupPathPrefix -Path 'C:\private-copy' -Prefix 'C:\private' | Should -BeFalse
            Test-DedupPathPrefix -Path '\\?\C:\PRIVATE\inner' -Prefix 'C:\private\' | Should -BeTrue
        }
    }

    It 'checks the state location against CLI exclusions before parsing its configuration' {
        $state = Join-Path $TestDrive 'excluded-state'
        [void][IO.Directory]::CreateDirectory($state)
        [IO.File]::WriteAllText((Join-Path $state 'config.json'), '{')
        $argsForState = @{ StateDirectory = $state; CustomCloudExclusions = $state }
        { Invoke-DedupMaster -Mode Configure @argsForState } | Should -Throw '*SAFETY_ABORT*'
        { Invoke-DedupAutoPilot @argsForState -LocalPaths @() } | Should -Throw '*SAFETY_ABORT*'
        { Restore-DedupQuarantine @argsForState -List } | Should -Throw '*SAFETY_ABORT*'
    }

    It 'exports a BOM-free plan with spreadsheet-safe display fields and unmodified in-memory paths' {
        InModuleScope DedupMasterPro -Parameters @{ Sandbox = $TestDrive } {
            $row = [pscustomobject]@{ GroupId = 'g'; TargetPath = '@profile:a'; SurvivorPath = '+profile:b' }
            $csv = Export-DedupPlan -Plan @($row) -Strategy TrashOnly -OutputDir $Sandbox
            $bytes = [IO.File]::ReadAllBytes($csv)
            ($bytes[0..2] -join ',') | Should -Not -Be '239,187,191'
            $display = Import-Csv -LiteralPath $csv
            $display.TargetPath | Should -BeExactly "'@profile:a"
            $display.SurvivorPath | Should -BeExactly "'+profile:b"
            $row.TargetPath | Should -BeExactly '@profile:a'
            $row.SurvivorPath | Should -BeExactly '+profile:b'
        }
    }
}

Describe 'Write-ahead recovery journal integrity' {
    It 'rejects a complete line with conflicting outcome fields before any recovery' {
        $file = Join-Path $TestDrive 'conflict.jsonl'
        [IO.File]::WriteAllText($file, '{"Phase":"ABORTED","Phase":"INTENT"}' + [char]10)
        { Restore-DedupQuarantine -ManifestPath $file -StateDirectory $TestDrive } | Should -Throw '*Duplicate WAL key*'
    }

    It 'refuses a journal hardlinked to another file before appending any bytes' {
        InModuleScope DedupMasterPro -Parameters @{ Sandbox = $TestDrive } {
            $data = Join-Path $Sandbox 'my-data.bin'
            $wal = Join-Path $Sandbox 'malicious.jsonl'
            [IO.File]::WriteAllText($data, 'do not change' + [char]10)
            $null = New-Item -ItemType HardLink -Path $wal -Target $data
            $record = @{ OperationId = [guid]::NewGuid().ToString(); Action = 'QuarantineLocal'; Phase = 'INTENT' }
            { Add-DedupWalRecord -Path $wal -Record $record } | Should -Throw '*SAFETY_ABORT*exactly one link*'
            [IO.File]::ReadAllText($data) | Should -BeExactly ('do not change' + [char]10)
        }
    }

    It 'rejects <Problem> before recovering any operation in the manifest' -ForEach @(
        @{ Problem = 'duplicate intent' }, @{ Problem = 'changed evidence' }, @{ Problem = 'orphan outcome' }
    ) {
        $wal = InModuleScope DedupMasterPro -Parameters @{ Sandbox = $TestDrive; Problem = $Problem } {
            $wal = New-DedupWal -StateDirectory $Sandbox
            $record = @{ OperationId = [guid]::NewGuid().ToString(); Action = 'QuarantineLocal'; Phase = 'INTENT'; SizeBytes = 1 }
            if ($Problem -ne 'orphan outcome') { Add-DedupWalRecord -Path $wal.Path -Record $record }
            if ($Problem -ne 'duplicate intent') { $record.Phase = 'COMMITTED' }
            if ($Problem -eq 'changed evidence') { $record.SizeBytes = 2 }
            Add-DedupWalRecord -Path $wal.Path -Record $record
            $wal
        }
        { Restore-DedupQuarantine -ManifestPath $wal.Path -StateDirectory $TestDrive } | Should -Throw '*SAFETY_ABORT*WAL*'
    }

    It 'does not treat a <Phase> intent as a crash even if matching staged data exists' -ForEach @(
        @{ Phase = 'FAILED' }, @{ Phase = 'ABORTED' }
    ) {
        Mock Get-DedupQuarantineRoot -ModuleName DedupMasterPro { Join-Path $TestDrive '_DedupMaster_Quarantine' }
        $fixture = InModuleScope DedupMasterPro -Parameters @{ Sandbox = $TestDrive; Outcome = $Phase } {
            $wal = New-DedupWal -StateDirectory $Sandbox
            $path = Join-Path $Sandbox 'original.bin'
            [IO.File]::WriteAllText($path, 'proof')
            $file = [DedupMaster.Native.DedupNativeV3]::HashFile($path, $false)
            $staged = Get-DedupQuarantinePath -Path $path -SessionStamp $wal.SessionStamp
            $record = @{
                OperationId = [guid]::NewGuid().ToString(); Action = 'QuarantineLocal'; Phase = 'INTENT'
                SourcePath = $path; QuarantinePath = $staged; SizeBytes = $file.Identity.SizeBytes
                SHA256 = $file.SHA256; InodeKey = $file.Identity.InodeKey
            }
            Add-DedupWalRecord -Path $wal.Path -Record $record
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($staged))
            [IO.File]::Move($path, $staged)
            $record.Phase = $Outcome
            Add-DedupWalRecord -Path $wal.Path -Record $record
            [pscustomobject]@{ Manifest = $wal.Path; Source = $path; Staged = $staged }
        }
        $result = Restore-DedupQuarantine -ManifestPath $fixture.Manifest -StateDirectory $TestDrive -Live -ExecutionToken RESTORE
        $result.Status | Should -Be 'Rejected'
        $result.Reason | Should -Match $Phase
        $fixture.Source | Should -Not -Exist
        [IO.File]::ReadAllText($fixture.Staged) | Should -BeExactly 'proof'
    }
}

Describe 'Journal boundaries and type checks' {
    It 'keeps a multi-block complete record and ignores an invalid multi-block tail' {
        InModuleScope DedupMasterPro -Parameters @{ Sandbox = $TestDrive } {
            $wal = New-DedupWal -StateDirectory $Sandbox
            $record = @{
                Phase = 'INTENT'; OperationId = [guid]::NewGuid().ToString()
                Action = 'QuarantineLocal'; Detail = 'x' * 70000
            }
            Add-DedupWalRecord -Path $wal.Path -Record $record
            $tail = [byte[]]::new(150000)
            $tail[0] = 255
            $stream = [IO.File]::Open($wal.Path, 'Append')
            try { $stream.Write($tail) } finally { $stream.Dispose() }
            $entries = @(Read-DedupWal -Path $wal.Path)
            $entries.Count | Should -Be 1
            $entries[0].Detail.Length | Should -Be 70000
            [IO.File]::WriteAllBytes($wal.Path, $tail)
            @(Read-DedupWal -Path $wal.Path).Count | Should -Be 0
        }
    }

    It 'rejects coerced schema versions, phase lookalikes and changed evidence types' {
        InModuleScope DedupMasterPro -Parameters @{ Sandbox = $TestDrive } {
            $path = Join-Path $Sandbox 'invalid-header.jsonl'
            $record = @{
                SchemaVersion = 1; Phase = 'INTENT'; OperationId = [guid]::NewGuid().ToString()
                Action = 'QuarantineLocal'; SizeBytes = 1
            }
            foreach ($value in $true, '1', @(1)) {
                $record.SchemaVersion = $value
                [IO.File]::WriteAllText($path, (ConvertTo-Json $record -Compress) + [char]10)
                { Read-DedupWal -Path $path } | Should -Throw '*Invalid WAL record*'
            }
            $record.SchemaVersion = 1
            $record.Phase = 'INT' + [char]173 + 'ENT'
            [IO.File]::WriteAllText($path, (ConvertTo-Json $record -Compress) + [char]10)
            { Read-DedupWal -Path $path } | Should -Throw '*Invalid WAL record*'
            { Add-DedupWalRecord -Path $path -Record $record } | Should -Throw '*Invalid WAL record*'
            $record.Phase = 'INTENT'
            $intent = [pscustomobject]$record
            $outcome = $intent.PSObject.Copy()
            $outcome.Phase = 'COMMITTED'
            $outcome.SizeBytes = '1'
            { Get-DedupWalPhase -Records @($intent, $outcome) } | Should -Throw '*SizeBytes conflicts*'
        }
    }
}
