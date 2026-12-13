BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../DedupMasterPro.psd1') -Force
}

Describe 'Migration guards' {
    BeforeEach {
        Mock Get-DedupQuarantineRoot -ModuleName DedupMasterPro { Join-Path $TestDrive '_DedupMaster_Quarantine' }
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $source = Join-Path $root 'source'
        $destination = Join-Path $root 'destination'
        $state = Join-Path $root 'state'
        $file = Join-Path $source 'content.bin'
        [void][IO.Directory]::CreateDirectory($source)
        [IO.File]::WriteAllText($file, 'independent bytes')
        $script:migration = @{ SourcePath = $source; DestinationPath = $destination; StateDirectory = $state; Live = $true }
    }

    It 'rejects missing authorization, nesting, and recovery journals inside either tree' {
        { Invoke-SafeFolderMigration @script:migration -ExecutionToken EXECUTE } |
            Should -Throw '*exact token MIGRATE*'
        foreach ($candidate in $source, (Join-Path $source 'nested')) {
            { Invoke-SafeFolderMigration -SourcePath $source -DestinationPath $candidate -StateDirectory $state } |
                Should -Throw '*SAFETY_ABORT*'
        }
        foreach ($inside in (Join-Path $source 'state'), (Join-Path $destination 'state')) {
            { Invoke-SafeFolderMigration -SourcePath $source -DestinationPath $destination -StateDirectory $inside -Live -ExecutionToken MIGRATE } |
                Should -Throw '*recovery journal outside*'
            $inside | Should -Not -Exist
        }
        $file | Should -Exist
        $destination | Should -Not -Exist
        $state | Should -Not -Exist
    }

    It 'blocks a would-be copy into a configured cloud exclusion under the new destination' {
        [void][IO.Directory]::CreateDirectory($state)
        $saved = @{ CustomCloudExclusions = @((Join-Path $destination 'content.bin')) }
        [IO.File]::WriteAllText((Join-Path $state 'config.json'), ($saved | ConvertTo-Json))
        { Invoke-SafeFolderMigration @script:migration -CustomCloudExclusions (Join-Path $root 'other') -ExecutionToken MIGRATE } |
            Should -Throw '*SAFETY_ABORT*excluded cloud path*'
        $destination | Should -Not -Exist
        (Join-Path $state 'manifests') | Should -Not -Exist
    }

    It 'inherits protection from a hardlink outside the migration source even with command-line paths' {
        $protected = Join-Path $root 'protected.bin'
        [void](New-Item -ItemType HardLink -Path $protected -Target $file)
        [void][IO.Directory]::CreateDirectory($state)
        $saved = @{ ProtectedPaths = @($protected) }
        [IO.File]::WriteAllText((Join-Path $state 'config.json'), ($saved | ConvertTo-Json))
        { Invoke-SafeFolderMigration @script:migration -ProtectedPaths (Join-Path $root 'other') -ExecutionToken MIGRATE } |
            Should -Throw '*SAFETY_ABORT*hardlink to protected path*'
        $destination | Should -Not -Exist
        [IO.File]::ReadAllText($protected) | Should -BeExactly 'independent bytes'
        [DedupMaster.Native.DedupNativeV3]::GetIdentity($file).NumberOfLinks | Should -Be 2
    }

    It 'rejects a matching SHA-256 if the destination shares the source inode' {
        # Substitute the copy output, leaving the full verification and move path intact.
        Mock Invoke-DedupRobocopy -ModuleName DedupMasterPro {
            [void](New-Item -ItemType HardLink -Path (Join-Path $Destination 'content.bin') -Target (Join-Path $Source 'content.bin'))
            return 1
        }
        { Invoke-SafeFolderMigration @script:migration -ExecutionToken MIGRATE } |
            Should -Throw '*SAFETY_ABORT_DRIFT*shared inode*'
        [IO.File]::ReadAllText($file) | Should -BeExactly 'independent bytes'
        $records = @(Get-ChildItem (Join-Path $state 'manifests') -Filter '*.jsonl' | Get-Content | ConvertFrom-Json)
        ($records.Phase -join ',') | Should -BeExactly 'INTENT,ABORTED'
        $records.Action | Should -Not -Contain 'MigrateFolder'
    }

    It 'produces identical SHA-256 trees with 1 or 4 workers and refuses named streams' {
        foreach ($index in 1..6) {
            [IO.File]::WriteAllText((Join-Path $source "$index.bin"), "candidate $index")
        }
        InModuleScope DedupMasterPro -Parameters @{ Tree = $source } {
            $single = Get-DedupTreeEvidence -Path $Tree -HashWorkers 1
            $parallel = Get-DedupTreeEvidence -Path $Tree -HashWorkers 4
            $parallel.Files.Count | Should -Be 7
            $single.Digest | Should -BeExactly $parallel.Digest
            $single.CopyDigest | Should -BeExactly $parallel.CopyDigest
        }
        [IO.File]::WriteAllText($file + ':extra-data', 'not in the primary stream')
        { Invoke-SafeFolderMigration @script:migration -ExecutionToken MIGRATE } |
            Should -Throw '*SAFETY_ABORT*named data streams*'
        $destination | Should -Not -Exist
        $state | Should -Not -Exist
    }
}
