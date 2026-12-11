BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../DedupMasterPro.psd1') -Force
}

Describe 'Read-only storage audit' {
    It 'exports readable report files without writing application state' {
        $reports = Join-Path $TestDrive 'reports'
        $state = Join-Path $TestDrive 'audit-state'
        $result = Invoke-StorageAudit -OutputDir $reports -StateDirectory $state

        [IO.Directory]::Exists($state) | Should -BeFalse
        $result.TextPath | Should -Exist
        $result.JsonPath | Should -Exist
        $strictUtf8 = [Text.UTF8Encoding]::new($false, $true)
        $reportBytes = [IO.File]::ReadAllBytes($result.JsonPath)
        ($reportBytes[0..2] -join ',') | Should -Not -Be '239,187,191'
        $report = $strictUtf8.GetString($reportBytes) | ConvertFrom-Json -AsHashtable
        $report.SchemaVersion | Should -Be 3
        $report.System.PowerShellVersion | Should -Be $PSVersionTable.PSVersion.ToString()
        $report.Keys | Should -Contain 'Topology'
        $report.Keys | Should -Contain 'Smart'
        $report.Keys | Should -Contain 'Level1Roots'
        $text = $strictUtf8.GetString([IO.File]::ReadAllBytes($result.TextPath))
        $text | Should -Match 'Windows Storage Audit'
        $text | Should -Match 'Logical-to-physical topology'
        $text | Should -Match 'Google DriveFS content caches'
    }

    It 'returns the storage snapshot without creating reports when the launcher uses WhatIf' {
        $reports = Join-Path $TestDrive 'preview-reports'
        $state = Join-Path $TestDrive 'preview-audit-state'
        $launcher = Join-Path $PSScriptRoot '../DedupMaster.ps1'
        Mock Resolve-DedupOutputDirectory -ModuleName DedupMasterPro { throw 'Report output is unavailable' }

        $preview = & $launcher -Mode Audit -WhatIf -OutputDir $reports -StateDirectory $state

        Should -Invoke Resolve-DedupOutputDirectory -ModuleName DedupMasterPro -Times 0 -Exactly
        $preview.Snapshot.SchemaVersion | Should -Be 3
        $preview.TextPath | Should -BeNullOrEmpty
        $preview.JsonPath | Should -BeNullOrEmpty
        [IO.Directory]::Exists($reports) | Should -BeFalse
        [IO.Directory]::Exists($state) | Should -BeFalse
    }

    It 'measures long-path account caches while skipping directory junctions' {
        $cacheRoot = Join-Path $TestDrive 'DriveFS'
        $cache = Join-Path $cacheRoot 'account-one/content_cache'
        $longFolder = [IO.Path]::Combine($cache, ('a' * 105), ('b' * 105))
        $longFile = [IO.Path]::Combine($longFolder, 'cache.bin')
        $junctionTarget = Join-Path $TestDrive 'unrelated'
        $junction = Join-Path $cache 'junction'
        $excluded = Join-Path $cache 'explicit-exclusion'
        $native = [DedupMaster.Native.DedupNativeV3]
        [void][IO.Directory]::CreateDirectory($native::LongPath($longFolder))
        [void][IO.Directory]::CreateDirectory($junctionTarget)
        [void][IO.Directory]::CreateDirectory($excluded)
        [IO.File]::WriteAllBytes($native::LongPath($longFile), [byte[]]@(1, 2, 3))
        [IO.File]::WriteAllBytes((Join-Path $junctionTarget 'untouched.bin'), [byte[]]@(4, 5, 6, 7))
        [IO.File]::WriteAllBytes((Join-Path $excluded 'excluded.bin'), [byte[]]@(8, 9))
        [void](New-Item -ItemType Junction -Path $junction -Target $junctionTarget)
        try {
            $longFile.Length | Should -BeGreaterThan 265
            $config = [ordered]@{ CustomCloudExclusions = @($excluded); ProtectedPaths = @() }
            $preview = Invoke-DriveFsCacheTool -CacheRoot $cacheRoot -StateDirectory (Join-Path $TestDrive 'drivefs-state') -Config $config
            $preview.DryRun | Should -BeTrue
            $preview.Caches.Count | Should -Be 1
            $preview.Caches[0].SizeBytes | Should -Be 3
            $preview.Caches[0].Files | Should -Be 1
            $preview.Caches[0].SkippedEntries | Should -Be 2
            $preview.ManifestPath | Should -BeNullOrEmpty
            [IO.File]::Exists($native::LongPath($longFile)) | Should -BeTrue
            $whatIf = Invoke-DriveFsCacheTool -CacheRoot $cacheRoot -Live -ExecutionToken PURGE -WhatIf -Config $config
            $whatIf.DryRun | Should -BeTrue
            $whatIf.ManifestPath | Should -BeNullOrEmpty
            { Invoke-DriveFsCacheTool -CacheRoot $cacheRoot -Live -ExecutionToken purge } | Should -Throw '*exact token PURGE*'
            { Invoke-DriveFsCacheTool -CacheRoot $cacheRoot -Live -ExecutionToken PURGE } | Should -Throw '*SAFETY_ABORT*'
        } finally {
            if ([IO.Directory]::Exists($junction)) { [IO.Directory]::Delete($junction) }
        }
    }

    It 'uses the effective DriveFS override and inspects only its account content_cache' {
        $policyRoot = Join-Path $TestDrive 'policy/content_cache'
        $policyAccount = Join-Path $policyRoot 'account/content_cache'
        $staleRoot = Join-Path $TestDrive 'user-cache'
        $staleAccount = Join-Path $staleRoot 'account/content_cache'
        [void][IO.Directory]::CreateDirectory($policyAccount)
        [void][IO.Directory]::CreateDirectory($staleAccount)
        [IO.File]::WriteAllBytes((Join-Path $policyRoot 'unrelated.bin'), [byte[]]@(1, 2, 3, 4))
        [IO.File]::WriteAllBytes((Join-Path $policyAccount 'current.bin'), [byte[]]@(1, 2))
        [IO.File]::WriteAllBytes((Join-Path $staleAccount 'stale.bin'), [byte[]]@(0))
        Mock Get-DedupDriveFsCacheSetting -ModuleName DedupMasterPro { $staleRoot }
        Mock Get-DedupDriveFsCacheSetting -ModuleName DedupMasterPro { $policyRoot } -ParameterFilter {
            $RegistryPath -eq 'HKEY_LOCAL_MACHINE\SOFTWARE\Policies\Google\DriveFS'
        }

        $preview = Invoke-DriveFsCacheTool -StateDirectory (Join-Path $TestDrive 'drivefs-policy-state')
        $preview.Errors.Count | Should -Be 0
        $preview.Caches.Count | Should -Be 1
        $preview.Caches[0].CachePath | Should -Be $policyAccount
        $preview.Caches[0].SizeBytes | Should -Be 2
        Should -Invoke Get-DedupDriveFsCacheSetting -ModuleName DedupMasterPro -Times 1 -Exactly
    }

    It 'fails closed when the effective DriveFS setting is unreadable' {
        Mock Get-DedupDriveFsCacheSetting -ModuleName DedupMasterPro { throw 'Registry read failed' }

        $preview = Invoke-DriveFsCacheTool -StateDirectory (Join-Path $TestDrive 'drivefs-error-state')
        $preview.Caches.Count | Should -Be 0
        $preview.Errors | Should -Match 'Registry read failed'
        { Invoke-DriveFsCacheTool -StateDirectory (Join-Path $TestDrive 'drivefs-error-state') -Live -ExecutionToken PURGE } |
            Should -Throw '*Cache discovery was incomplete*'
        Should -Invoke Get-DedupDriveFsCacheSetting -ModuleName DedupMasterPro -Times 2 -Exactly
    }

    It 'captures separated process streams and applies the audit deadline' {
        $module = Get-Module DedupMasterPro
        $result = & $module {
            $script = '[Console]::Write("audit output"); [Console]::Error.Write("audit diagnostic"); exit 7'
            Invoke-DedupAuditProcess -FilePath (Join-Path $PSHOME 'pwsh.exe') -Arguments '-NoProfile', '-Command', $script
        }
        @($result).Count | Should -Be 1
        $result.ExitCode | Should -Be 7
        $result.StdOut | Should -BeExactly 'audit output'
        $result.StdErr | Should -BeExactly 'audit diagnostic'
        {
            & $module {
                Invoke-DedupAuditProcess -FilePath (Join-Path $PSHOME 'pwsh.exe') -Arguments '-NoProfile', '-Command', 'Start-Sleep -Seconds 10' -TimeoutSeconds 1
            }
        } | Should -Throw -ExpectedMessage '*1 second timeout*'
    }
}

Describe 'Interactive hardlink-aware planning' {
    BeforeAll {
        $local = Join-Path $TestDrive 'review'
        [void][IO.Directory]::CreateDirectory($local)
        foreach ($name in 'a.dat', 'b.dat', 'c.dat') {
            [IO.File]::WriteAllText((Join-Path $local $name), 'same bytes')
        }
        $scan = Invoke-DedupScan -LocalPaths $local -MinSizeMB 0 -StateDirectory (Join-Path $TestDrive 'review-state')
        $script:reviewGroup = $scan.Groups[0]
        $script:reviewModule = Get-Module DedupMasterPro
    }

    It 'rejects removal of every active inode' {
        { & $script:reviewModule { param($Group) Get-DedupReviewPlan -Group $Group -Entries $Group.Entries -Command 'd 1,2,3' -KeepPolicy LocalFirst } $script:reviewGroup } |
            Should -Throw '*SAFETY_ABORT*last active copy*'
    }

    It 'deduplicates explicit target indices and retains an active survivor' {
        $plan = @(& $script:reviewModule { param($Group) Get-DedupReviewPlan -Group $Group -Entries $Group.Entries -Command 'd 2, 2' -KeepPolicy LocalFirst } $script:reviewGroup)
        $plan.Count | Should -Be 1
        $plan[0].Action | Should -Be 'QuarantineLocal'
        $plan[0].TargetPath | Should -Be $script:reviewGroup.Entries[1].FullPath
        $plan[0].SurvivorPath | Should -Not -Be $plan[0].TargetPath
        @($script:reviewGroup.Entries | Where-Object Deleted).Count | Should -Be 0
    }
}
