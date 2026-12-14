BeforeAll {
    Import-Module "$PSScriptRoot/../DedupMasterPro.psd1" -Force
}

Describe 'Explicit scope cannot expand to a default scan' {
    BeforeEach {
        Mock Get-DedupStorageTopology -ModuleName DedupMasterPro { throw 'Unexpected fixed-volume discovery.' }
        Mock Get-DedupLocalInventory -ModuleName DedupMasterPro { throw 'Unexpected local inventory.' }
    }

    It 'rejects a blank remote in Scan and Auto before local discovery' {
        foreach ($mode in 'Scan','Auto') {
            { Invoke-DedupMaster -Mode $mode -DriveRemote '' -StateDirectory $TestDrive } |
                Should -Throw '*DriveRemote cannot be empty*'
        }
        Should -Invoke Get-DedupStorageTopology -ModuleName DedupMasterPro -Times 0 -Exactly
    }

    It 'rejects an explicitly empty in-memory scan before AutoPilot starts another scan' {
        foreach ($inputScan in $null, @(), $false) {
            { Invoke-DedupAutoPilot -Scan $inputScan -StateDirectory $TestDrive } |
                Should -Throw '*Scan cannot be empty*'
        }
        Should -Invoke Get-DedupLocalInventory -ModuleName DedupMasterPro -Times 0 -Exactly
    }

    It 'rejects roots that would be ignored with a supplied scan' {
        $scan = [pscustomobject]@{ Groups = @() }
        { Invoke-DedupAutoPilot -Scan $scan -LocalPaths $TestDrive } | Should -Throw '*cannot narrow*'
        { Invoke-DedupAutoPilot -Scan $scan -DriveRemote 'fixture:' } | Should -Throw '*cannot narrow*'
    }
}

Describe 'Selective restoration' {
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $data = [IO.Directory]::CreateDirectory("$root\data").FullName
        $state = "$root\state"
        Mock Get-DedupQuarantineRoot -ModuleName DedupMasterPro { Join-Path $TestDrive '_DedupMaster_Quarantine' }
        foreach ($name in 'a','b','c') { [IO.File]::WriteAllText("$data\$name.bin", 'fixture') }
        $auto = @{
            LocalPaths = $data; StateDirectory = $state; MinSizeMB = 0; OutputDir = $root
            AutoStrategy = 'QuarantineOnly'; Live = $true; ExecutionToken = 'EXECUTE'
        }
        $script:batch = Invoke-DedupAutoPilot @auto
        $batch.Results.Count | Should -Be 2
        $script:restore = @{ ManifestPath = $batch.WalPath; StateDirectory = $state }
    }

    It 'rejects an empty selection even with live authorization' {
        { Restore-DedupQuarantine @restore -OperationId @() -Live -ExecutionToken RESTORE } |
            Should -Throw '*OperationId*'
        { Invoke-DedupMaster @restore -Mode Restore -OperationId $null } | Should -Throw '*OperationId*'
        @(Restore-DedupQuarantine @restore).Count | Should -Be 2
        foreach ($item in $batch.Results) { $item.QuarantinePath | Should -Exist }
    }

    It 'validates the entire selection before applying any matching ID' {
        $id = [guid]$batch.Results[0].OperationId
        foreach ($other in [guid]::Empty, [guid]::NewGuid(), $id) {
            { Restore-DedupQuarantine @restore -OperationId $id,$other -Live -ExecutionToken RESTORE } |
                Should -Throw '*OperationId*'
        }
        foreach ($item in $batch.Results) { $item.QuarantinePath | Should -Exist }
        $result = Restore-DedupQuarantine @restore -OperationId $id -Live -ExecutionToken RESTORE
        $result.Status | Should -Be 'Restored'
        $batch.Results[0].SourcePath | Should -Exist
        $batch.Results[1].QuarantinePath | Should -Exist
    }

    It 'refuses alternate destinations reserved for operational state and recovery' {
        $record = $batch.Results[0]
        foreach ($name in 'config.json','hash_cache.json','last_scan_v3.json','manifests\new.jsonl',
                'config.json\child','saved.dedup_bak_0123456789abcdef0123456789abcdef') {
            $destination = Join-Path $restore.StateDirectory $name
            $result = Restore-DedupQuarantine @restore -OperationId $record.OperationId -RestorePath $destination
            $result.Status | Should -Be 'Rejected'
            $result.Reason | Should -Match 'reserved'
        }
        $record.QuarantinePath | Should -Exist
    }

    It 'keeps a collision out of a blank menu selection even when the path becomes vacant' {
        $blocked = $batch.Results[0]
        [IO.File]::WriteAllText($blocked.SourcePath, 'new occupant')
        $answers = [Collections.Generic.Queue[string]]::new([string[]]@('6','1','','RESTORE','q'))
        Mock Show-DedupConsoleDashboard -ModuleName DedupMasterPro {}
        Mock Read-Host -ModuleName DedupMasterPro {
            if (!$answers.Count) { return 'q' }
            $answer = $answers.Dequeue()
            if ($answer -eq 'RESTORE') {
                [IO.File]::Move($blocked.SourcePath, "$($blocked.SourcePath).other")
            }
            $answer
        }
        Invoke-DedupMaster -Mode Menu -Live -StateDirectory $restore.StateDirectory 6>$null
        $batch.Results[1].SourcePath | Should -Exist
        $blocked.SourcePath | Should -Not -Exist
        $blocked.QuarantinePath | Should -Exist
        [IO.File]::ReadAllText("$($blocked.SourcePath).other") | Should -BeExactly 'new occupant'
    }
}
