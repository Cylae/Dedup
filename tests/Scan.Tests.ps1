BeforeAll {
    $script:scanModule = Import-Module (Join-Path $PSScriptRoot '../DedupMasterPro.psd1') -PassThru -Force
}

Describe 'NTFS inventory and content grouping' {
    BeforeEach {
        $script:scanRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:scanData = Join-Path $script:scanRoot 'data'
        $script:scanState = Join-Path $script:scanRoot 'state'
        $null = [IO.Directory]::CreateDirectory($script:scanData)
    }

    It 'rejects a near-duplicate that collides in size and both quick hash windows' {
        $data = [byte[]]::new(192KB)
        $left = Join-Path $script:scanData 'left.bin'
        $right = Join-Path $script:scanData 'right.bin'
        $different = Join-Path $script:scanData 'different.bin'
        [IO.File]::WriteAllBytes($left, $data)
        [IO.File]::WriteAllBytes($right, $data)
        $data[96KB] = 1
        [IO.File]::WriteAllBytes($different, $data)

        $scan = Invoke-DedupScan -LocalPaths $script:scanData -MinSizeMB 0 -StateDirectory $script:scanState
        $scan.DryRun | Should -BeTrue
        $scan.Groups.Count | Should -Be 1
        $scan.Groups[0].Entries.Count | Should -Be 2
        $scan.Groups[0].Entries.FullPath | Should -Contain $left
        $scan.Groups[0].Entries.FullPath | Should -Contain $right
        $scan.Groups[0].Entries.FullPath | Should -Not -Contain $different
        $scan.Statistics.QuickHashes | Should -Be 3
        $scan.Statistics.FullHashes | Should -Be 3
        $script:scanState | Should -Not -Exist
    }

    It 'only persists with the execution token and invalidates a same-size in-place edit' {
        $left = Join-Path $script:scanData 'left.bin'
        $right = Join-Path $script:scanData 'right.bin'
        [IO.File]::WriteAllText($left, 'cache me')
        [IO.File]::WriteAllText($right, 'cache me')
        $parameters = @{ LocalPaths = $script:scanData; MinSizeMB = 0; StateDirectory = $script:scanState }
        { Invoke-DedupScan @parameters -Live } | Should -Throw '*SAFETY_ABORT*'
        $script:scanState | Should -Not -Exist
        $first = Invoke-DedupScan @parameters -Live -ExecutionToken EXECUTE
        $first.Statistics.FullHashes | Should -Be 2
        $cachePath = Join-Path $script:scanState 'hash_cache.json'
        $cachePath | Should -Exist
        $cacheHash = (Get-FileHash -LiteralPath $cachePath).Hash

        $second = Invoke-DedupScan @parameters
        $second.Statistics.FullCacheHits | Should -Be 2
        $second.Statistics.FullHashes | Should -Be 0
        $originalWriteTime = [IO.File]::GetLastWriteTimeUtc($right)
        [IO.File]::WriteAllText($right, 'change!!')
        [IO.File]::SetLastWriteTimeUtc($right, $originalWriteTime)
        [IO.File]::GetLastWriteTimeUtc($right) | Should -Be $originalWriteTime
        $third = Invoke-DedupScan @parameters
        $third.Statistics.QuickCacheHits | Should -Be 1
        $third.Statistics.QuickHashes | Should -Be 1
        $third.Groups.Count | Should -Be 0
        (Get-FileHash -LiteralPath $cachePath).Hash | Should -Be $cacheHash
    }

    It 'detects peers outside scan roots, propagates protection and accounts for zero recoverable bytes' {
        $outside = Join-Path $script:scanRoot 'protected'
        $null = [IO.Directory]::CreateDirectory($outside)
        $first = Join-Path $script:scanData 'a.bin'
        $peer = Join-Path $outside 'z.bin'
        $separate = Join-Path $script:scanData 'b.bin'
        [IO.File]::WriteAllText($first, 'peer data')
        $null = New-Item -ItemType HardLink -Path $peer -Target $first
        $peersOnly = Invoke-DedupScan -LocalPaths $script:scanRoot -MinSizeMB 0 -StateDirectory $script:scanState
        $peersOnly.Groups.Count | Should -Be 0
        $peersOnly.Statistics.ExistingHardlinkPeers | Should -Be 1

        [IO.File]::WriteAllText($separate, 'peer data')
        $scan = Invoke-DedupScan -LocalPaths $script:scanData -MinSizeMB 0 -StateDirectory $script:scanState `
            -ProtectedPaths @($outside, 'cloudfixture:protected')
        $scan.Groups.Count | Should -Be 1
        $entry = $scan.Groups[0].Entries | Where-Object LinkCount -EQ 2
        $entry.FullPath | Should -Be $first
        $entry.PeerPaths | Should -Contain $peer
        $entry.PeerPaths | Should -Contain $first
        $entry.InScopePeerPaths.Count | Should -Be 1
        $entry.IsProtected | Should -BeTrue
        $scan.Groups[0].Survivor.FullPath | Should -Be $first

        $newest = Invoke-DedupScan -LocalPaths $script:scanData -MinSizeMB 0 -StateDirectory $script:scanState -KeepPolicy Newest
        $newest.Groups[0].Survivor.FullPath | Should -Be $separate
        $newest.Groups[0].RecoverableBytes | Should -Be 0
    }

    It 'excludes real offline files and recognizes both recall flags and cloud reparse tags' {
        $offlinePath = Join-Path $script:scanData 'offline.bin'
        $available = Join-Path $script:scanData 'available.bin'
        [IO.File]::WriteAllText($offlinePath, 'same')
        [IO.File]::WriteAllText($available, 'same')
        [IO.File]::SetAttributes($offlinePath, [IO.FileAttributes]::Offline)
        $scan = Invoke-DedupScan -LocalPaths $script:scanData -MinSizeMB 0 -StateDirectory $script:scanState
        $scan.Statistics.LocalIndexed | Should -Be 1
        $scan.Groups.Count | Should -Be 0
        [DedupMaster.Native.DedupNativeV3]::IsUnsafe(0x00040000, 0) | Should -BeTrue
        [DedupMaster.Native.DedupNativeV3]::IsUnsafe(0x00400000, 0) | Should -BeTrue
        [DedupMaster.Native.DedupNativeV3]::IsUnsafe(0, [uint32]2415980570L) | Should -BeTrue
        & $script:scanModule {
            Test-DedupCloudVolume -Volume ([pscustomobject]@{
                    DriveType = 2; Size = 128GB; FileSystem = 'FAT32'; VolumeName = 'USB'; ProviderName = ''
                })
        } | Should -BeFalse
    }

    It 'honors a local cloud exclusion supplied using its Windows short name' {
        $folder = Join-Path $script:scanData 'Excluded Cloud Fixture'
        $null = [IO.Directory]::CreateDirectory($folder)
        [IO.File]::WriteAllText((Join-Path $folder 'cloud-copy.bin'), 'same')
        [IO.File]::WriteAllText((Join-Path $script:scanData 'regular.bin'), 'same')
        $shortPath = (New-Object -ComObject Scripting.FileSystemObject).GetFolder($folder).ShortPath
        $scan = Invoke-DedupScan -LocalPaths $script:scanData -MinSizeMB 0 -StateDirectory $script:scanState `
            -CustomCloudExclusions $shortPath
        $scan.Statistics.LocalIndexed | Should -Be 1
        $scan.Groups.Count | Should -Be 0
    }

    It 'combines saved and per-scan protections, extensions and exclusions' {
        $paths = @('first.bin','second.bin','third.bin','skip.tmp','skip.bak','blocked.bin','cloud.bin') |
            ForEach-Object { Join-Path $script:scanData $_ }
        foreach ($path in $paths) { [IO.File]::WriteAllText($path, 'sample') }
        $null = Invoke-DedupMaster -Mode Configure -StateDirectory $script:scanState -ProtectedPaths $paths[0] `
            -CustomCloudExclusions $paths[5] -ExcludedExtensions 'tmp' -Live -ExecutionToken EXECUTE
        $scan = Invoke-DedupScan -LocalPaths $script:scanData -StateDirectory $script:scanState -MinSizeMB 0 `
            -ProtectedPaths $paths[1] -CustomCloudExclusions $paths[6] -ExcludedExtensions 'BAK'
        $scan.Statistics.LocalIndexed | Should -Be 3
        $scan.Groups.Count | Should -Be 1
        $kept = @($scan.Groups[0].Entries | Where-Object IsProtected -EQ $true)
        $kept.Count | Should -Be 2
        $kept.FullPath | Should -Contain $paths[0]
        $kept.FullPath | Should -Contain $paths[1]
        $scan.Groups[0].RecoverableBytes | Should -Be 6
    }

    It 'blocks state reads and writes under an excluded <Location>' -ForEach @(
        @{ Location = 'directory' }, @{ Location = 'hash_cache.json' }, @{ Location = 'last_scan_v3.json' }
    ) {
        $blocked = if ($Location -eq 'directory') { $script:scanState } else { Join-Path $script:scanState $Location }
        {
            Invoke-DedupScan -LocalPaths $script:scanData -StateDirectory $script:scanState `
                -CustomCloudExclusions $blocked -Live -ExecutionToken EXECUTE
        } | Should -Throw '*SAFETY_ABORT*'
        $script:scanState | Should -Not -Exist
    }

    It 'does not deduplicate its own state or a peer of a journal file' {
        $manifestDirectory = Join-Path $script:scanData 'manifests'
        $null = [IO.Directory]::CreateDirectory($manifestDirectory)
        $journal = Join-Path $manifestDirectory 'manifest_demo.jsonl'
        foreach ($path in 'config.json','hash_cache.json','hash_cache.json.lock','last_scan_v3.json','ordinary.json') {
            [IO.File]::WriteAllText((Join-Path $script:scanData $path), '{}')
        }
        [IO.File]::WriteAllText($journal, '{}')
        $null = New-Item -ItemType HardLink -Path (Join-Path $script:scanData 'another.json') -Target $journal
        $scan = Invoke-DedupScan -LocalPaths $script:scanData -StateDirectory $script:scanData -MinSizeMB 0
        $scan.Statistics.LocalIndexed | Should -Be 2
        $scan.Statistics.CandidateInodes | Should -Be 1
        $scan.Groups.Count | Should -Be 0
    }

    It 'keeps interrupted hardlink backups out of the scan, including aliases elsewhere' {
        $backup = Join-Path $script:scanData "copy.dedup_bak_$([guid]::NewGuid().ToString('N'))"
        $shortBackup = Join-Path $script:scanData ".dedup_bak_$([guid]::NewGuid().ToString('N'))"
        foreach ($file in $backup,$shortBackup,(Join-Path $script:scanData 'active')) {
            [IO.File]::WriteAllText($file, 'untouched')
        }
        $null = New-Item -ItemType HardLink -Path (Join-Path $script:scanData 'alias') -Target $backup
        $scan = Invoke-DedupScan -LocalPaths $script:scanData -StateDirectory $script:scanState -MinSizeMB 0
        $scan.Statistics.LocalIndexed | Should -Be 2
        $scan.Statistics.CandidateInodes | Should -Be 1
        $scan.Groups.Count | Should -Be 0
    }

    It 'does not hash a local alias of an excluded cloud peer' {
        $blocked = Join-Path $script:scanRoot 'excluded.bin'
        [IO.File]::WriteAllText($blocked, 'payload')
        $null = New-Item -ItemType HardLink -Path (Join-Path $script:scanData 'alias') -Target $blocked
        [IO.File]::WriteAllText((Join-Path $script:scanData 'independent'), 'payload')
        $scan = Invoke-DedupScan -LocalPaths $script:scanData -StateDirectory $script:scanState -MinSizeMB 0 `
            -CustomCloudExclusions $blocked
        $scan.Statistics.LocalIndexed | Should -Be 2
        $scan.Statistics.CandidateInodes | Should -Be 1
        $scan.Statistics.QuickHashes | Should -Be 0
        $scan.Statistics.FullHashes | Should -Be 0
        $scan.Groups.Count | Should -Be 0
    }

    It 'does not follow a junction, a blacklisted subtree or overlapping scan roots' {
        $blacklist = Join-Path $script:scanData 'node_modules'
        $outside = Join-Path $script:scanRoot 'outside'
        foreach ($directory in $blacklist, $outside, $script:scanData) {
            $null = [IO.Directory]::CreateDirectory($directory)
            [IO.File]::WriteAllText((Join-Path $directory 'identical.bin'), 'identical')
        }
        $junction = Join-Path $script:scanData 'junction'
        $null = New-Item -ItemType Junction -Path $junction -Target $outside
        $single = Join-Path $script:scanData 'identical.bin'
        $scan = Invoke-DedupScan -LocalPaths $script:scanData,$single,$junction,$blacklist `
            -StateDirectory $script:scanState -MinSizeMB 0
        $scan.Statistics.LocalIndexed | Should -Be 1
        $scan.Groups.Count | Should -Be 0
    }

    It 'exports one CSV row per duplicate entry and keeps JSON as the default' {
        $left = Join-Path $script:scanData "caf$([char]0xE9), 2026.bin"
        $right = Join-Path $script:scanData 'copy.bin'
        [IO.File]::WriteAllText($left, 'same')
        [IO.File]::WriteAllText($right, 'same')
        $reports = Join-Path $script:scanRoot 'report'
        $launcher = Join-Path $PSScriptRoot '../DedupMaster.ps1'
        $options = @{
            LocalPaths = $script:scanData; MinSizeMB = 0; StateDirectory = $script:scanState
            ProtectedPaths = @($left); ExportReport = $true; OutputDir = $reports
        }

        $scan = & $launcher -Mode Scan @options -ReportFormat Csv
        $scan.ReportPath | Should -Match '\.csv$'
        $bytes = [IO.File]::ReadAllBytes($scan.ReportPath)
        [Convert]::ToHexString($bytes, 0, 3) | Should -Not -Be 'EFBBBF'
        [Text.UTF8Encoding]::new($false, $true).GetString($bytes) | Should -Match ([regex]::Escape($left))
        $rows = @(Import-Csv -LiteralPath $scan.ReportPath)
        $rows.Count | Should -Be 2
        ($rows | Where-Object IsSurvivor -EQ 'True').Path | Should -BeExactly $left
        ($rows | Where-Object IsProtected -EQ 'True').Path | Should -BeExactly $left
        ($rows | Where-Object IsSurvivor -EQ 'False').Path | Should -BeExactly $right
        $rows[0].GroupId | Should -BeExactly $scan.Groups[0].Id
        $rows[0].SizeBytes | Should -Be '4'
        $rows[0].LinkCount | Should -Be '1'
        $rows[0].Source | Should -Be 'Local'

        $default = Invoke-DedupScan @options
        $default.ReportPath | Should -Match '\.json$'
        $document = Get-Content -LiteralPath $default.ReportPath -Raw | ConvertFrom-Json
        $document.SchemaVersion | Should -Be 3
        $document.Groups[0].Survivor.FullPath | Should -BeExactly $left
    }

    It 'exports just CSV headers for an empty scan and skips CSV writes under WhatIf' {
        $reports = Join-Path $script:scanRoot 'report'
        $options = @{
            LocalPaths = $script:scanData; StateDirectory = $script:scanState
            ExportReport = $true; OutputDir = $reports; ReportFormat = 'Csv'
        }
        $preview = Invoke-DedupScan @options -WhatIf
        $preview.ReportPath | Should -BeNullOrEmpty
        $reports | Should -Not -Exist

        $scan = Invoke-DedupScan @options
        @(Get-Content -LiteralPath $scan.ReportPath).Count | Should -Be 1
        Get-Content -LiteralPath $scan.ReportPath |
            Should -BeExactly 'GroupId,Kind,Source,Path,SizeBytes,ModifiedUtc,LinkCount,IsSurvivor,IsProtected'
        @(Import-Csv -LiteralPath $scan.ReportPath).Count | Should -Be 0
    }

    It 'leaves state and reports unwritten when WhatIf is requested' {
        $reportDirectory = Join-Path $script:scanRoot 'report'
        $result = Invoke-DedupScan -LocalPaths $script:scanData -MinSizeMB 0 -StateDirectory $script:scanState `
            -ExportReport -OutputDir $reportDirectory -Live -ExecutionToken EXECUTE -WhatIf
        $result.DryRun | Should -BeTrue
        $result.ReportPath | Should -BeNullOrEmpty
        $script:scanState | Should -Not -Exist
        $reportDirectory | Should -Not -Exist
    }

    It 'honors cancellation for an empty scan scope' {
        $cancellation = [Threading.CancellationTokenSource]::new()
        try {
            $cancellation.Cancel()
            {
                Invoke-DedupScan -LocalPaths @() -StateDirectory $script:scanState -CancellationToken $cancellation.Token
            } | Should -Throw -ErrorId 'OperationCanceledException,Invoke-DedupScan'
        } finally { $cancellation.Dispose() }
    }

    It 'leaves state and reports unwritten when grouping is canceled' {
        $script:scanCancellation = [Threading.CancellationTokenSource]::new()
        Mock Get-DedupChecksumGroup -ModuleName DedupMasterPro { $script:scanCancellation.Cancel() }
        $reportDirectory = Join-Path $script:scanRoot 'report'
        try {
            {
                Invoke-DedupScan -LocalPaths @() -StateDirectory $script:scanState -CancellationToken $script:scanCancellation.Token `
                    -Live -ExecutionToken EXECUTE -ExportReport -OutputDir $reportDirectory
            } | Should -Throw -ErrorId 'OperationCanceledException,Invoke-DedupScan'
            Should -Invoke Get-DedupChecksumGroup -ModuleName DedupMasterPro -Times 1 -Exactly
            $script:scanState | Should -Not -Exist
            $reportDirectory | Should -Not -Exist
        } finally { $script:scanCancellation.Dispose() }
    }
}

Describe 'Storage placement and deterministic survivors' {
    It 'uses the unique storage ID ahead of a shared USB bridge serial or a misleading disk number' {
        $physical = @(
            [pscustomobject]@{ DeviceId = '2'; UniqueId = 'alpha'; SerialNumber = 'bridge' }
            [pscustomobject]@{ DeviceId = '8'; UniqueId = 'beta'; SerialNumber = 'bridge' }
        )
        $disk = [pscustomobject]@{ Number = 2; UniqueId = ' beta '; SerialNumber = 'bridge' }
        $picked = & $script:scanModule { param($d,$p) Get-DedupPhysicalDiskMatch -Disk $d -Physical $p } $disk $physical
        $picked.DeviceId | Should -Be '8'
        $disk.UniqueId = ''
        & $script:scanModule { param($d,$p) Get-DedupPhysicalDiskMatch -Disk $d -Physical $p } $disk $physical |
            Should -BeNullOrEmpty
    }

    It 'shares one queue per disk and bounds rotational, unknown, NVMe and SSD scheduling' {
        $schedule = & $script:scanModule {
            Get-DedupHashSchedule -Drives @(
                @{ DriveLetter = 'C'; DiskNumber = 0; MediaType = 'SSD'; BusType = 'SATA' }
                @{ DriveLetter = 'D'; DiskNumber = 1; MediaType = 'HDD'; BusType = 'USB' }
                @{ DriveLetter = 'E'; DiskNumber = 1; MediaType = 'HDD'; BusType = 'USB' }
                @{ DriveLetter = 'F'; DiskNumber = 2; MediaType = 'Unknown'; BusType = 'USB' }
                @{ DriveLetter = 'G'; DiskNumber = 3; MediaType = 'Unknown'; BusType = 'NVMe' }
            )
        }
        [object]::ReferenceEquals($schedule.ByLetter.D, $schedule.ByLetter.E) | Should -BeTrue
        [object]::ReferenceEquals($schedule.ByLetter.D, $schedule.ByLetter.F) | Should -BeFalse
        $schedule.ByLetter.C.Threshold | Should -Be 4
        $schedule.ByLetter.D.Threshold | Should -Be 1
        $schedule.ByLetter.F.Threshold | Should -Be 1
        $schedule.ByLetter.G.Threshold | Should -Be 4
        $schedule.Fallback.Threshold | Should -Be 1
    }

    It 'ranks <Policy> deterministically, keeps protected peers first and excludes deleted entries' -ForEach @(
        @{ Policy = 'Newest'; Winner = 'cloudfixture:new' }
        @{ Policy = 'Oldest'; Winner = 'D:\A.bin' }
        @{ Policy = 'LocalFirst'; Winner = 'D:\A.bin' }
        @{ Policy = 'DriveFirst'; Winner = 'cloudfixture:new' }
        @{ Policy = 'ShortestPath'; Winner = 'D:\x' }
    ) {
        $ticks = [DateTime]::UtcNow.Ticks
        $entries = @(
            @{ Source = 'Drive'; FullPath = 'cloudfixture:new'; LastWriteTimeUtcTicks = $ticks + 2; Deleted = $false; IsProtected = $false }
            @{ Source = 'Local'; FullPath = 'D:\B.bin'; LastWriteTimeUtcTicks = $ticks; Deleted = $false; IsProtected = $false }
            @{ Source = 'Local'; FullPath = 'D:\A.bin'; LastWriteTimeUtcTicks = $ticks; Deleted = $false; IsProtected = $false }
            @{ Source = 'Local'; FullPath = 'D:\x'; LastWriteTimeUtcTicks = $ticks + 1; Deleted = $false; IsProtected = $false }
        )
        $select = { param($e,$p) Select-DedupSurvivor -Entries $e -KeepPolicy $p }
        (& $script:scanModule $select $entries $Policy).FullPath | Should -BeExactly $Winner
        $entries[1].IsProtected = $true
        (& $script:scanModule $select $entries $Policy).FullPath | Should -BeExactly 'D:\B.bin'
        $entries[1].Deleted = $true
        [array]::Reverse($entries)
        (& $script:scanModule $select $entries $Policy).FullPath | Should -BeExactly $Winner
        foreach ($item in $entries) { $item.Deleted = $true }
        { & $script:scanModule $select $entries $Policy } | Should -Throw '*SAFETY_ABORT*'
    }
}

Describe 'Google Drive zero-download transport' {
    BeforeAll {
        function Write-TestDriveInventory {
            param([object[]]$Items, [string]$Path)
            $lines = $Items | ForEach-Object { ConvertTo-Json -Compress -InputObject $_ }
            $eol = [Environment]::NewLine
            [IO.File]::WriteAllText($Path, "[$eol$($lines -join ",$eol")$eol]$eol")
        }

        $script:shimDirectory = Join-Path $TestDrive 'shim'
        $null = [IO.Directory]::CreateDirectory($script:shimDirectory)
        $compiler = Join-Path $env:WINDIR 'Microsoft.NET/Framework64/v4.0.30319/csc.exe'
        if (-not [IO.File]::Exists($compiler)) {
            $compiler = Join-Path $env:WINDIR 'Microsoft.NET/Framework/v4.0.30319/csc.exe'
        }
        $source = Join-Path $PSScriptRoot 'fixtures/RcloneShim.cs'
        $output = Join-Path $script:shimDirectory 'rclone.exe'
        $compilation = & $compiler /nologo /target:exe "/out:$output" $source 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Could not compile rclone shim: $compilation" }
        $script:previousPath = $env:PATH
        $script:previousFixtures = $env:DEDUP_TEST_RCLONE_FIXTURES
        $script:previousMode = $env:DEDUP_TEST_RCLONE_MODE
        $env:PATH = "$script:shimDirectory;$env:PATH"
    }

    BeforeEach {
        $script:driveFixture = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = [IO.Directory]::CreateDirectory($script:driveFixture)
        $env:DEDUP_TEST_RCLONE_FIXTURES = $script:driveFixture
        $env:DEDUP_TEST_RCLONE_MODE = $null
        $script:driveStrong = [ordered]@{
            IsDir = $false; Path = 'strong file.txt'; Size = 4; ID = 'strong-id'; ModTime = '2024-01-02T03:04:05.001Z'
            Hashes = @{ 'SHA-256' = '0967115F2813A3541EAEF77DE9D9D5773F1C0C04314B0BBFE4FF3B3B1C55B5D5'
                MD5 = '51037A4A37730F52C8732586D3AAA316' }
        }
        $script:driveWeak = [ordered]@{
            IsDir = $false; Path = 'weak.txt'; Size = 4; ID = 'weak-id'; ModTime = '2024-01-02T03:04:05.002Z'
            Hashes = @{ MD5 = '51037A4A37730F52C8732586D3AAA316' }
        }
        $strongJson = ConvertTo-Json -InputObject $script:driveStrong -Compress
        $weakJson = ConvertTo-Json -InputObject $script:driveWeak -Compress
        [IO.File]::WriteAllText((Join-Path $script:driveFixture 'remotes.json'), '[{"name":"cloudfixture","type":"drive","source":"file"}]')
        [IO.File]::WriteAllText((Join-Path $script:driveFixture 'inventory.json'), "[`n$strongJson,`n$weakJson`n]`n")
        [IO.File]::WriteAllText((Join-Path $script:driveFixture 'stat-strong file.txt.json'), $strongJson)
        [IO.File]::WriteAllText((Join-Path $script:driveFixture 'stat-weak.txt.json'), $weakJson)
    }

    AfterAll {
        $env:PATH = $script:previousPath
        $env:DEDUP_TEST_RCLONE_FIXTURES = $script:previousFixtures
        $env:DEDUP_TEST_RCLONE_MODE = $script:previousMode
    }

    It 'refuses a PATH executable within a custom cloud exclusion before launching it' {
        $savedPath = $env:PATH
        try {
            $env:PATH = $script:shimDirectory
            { Invoke-DedupScan -DriveRemote 'cloudfixture:' -StateDirectory $script:driveFixture -CustomCloudExclusions $script:shimDirectory } |
                Should -Throw '*safe PATH entry*'
        } finally { $env:PATH = $savedPath }
        (Join-Path $script:driveFixture 'calls.tsv') | Should -Not -Exist
    }

    It 'streams SHA-256 and MD5-only records and performs no file-content command during a dry scan' {
        $local = Join-Path $script:driveFixture 'local.txt'
        [IO.File]::WriteAllText($local, 'same')
        $scan = Invoke-DedupScan -LocalPaths $local -DriveRemote 'cloudfixture:/' -MinSizeMB 0 `
            -KeepPolicy DriveFirst -StateDirectory (Join-Path $script:driveFixture 'state')
        $scan.Groups.Count | Should -Be 1
        $scan.Groups[0].Kind | Should -Be 'Cross'
        $scan.Groups[0].Entries.Count | Should -Be 3
        $scan.Groups[0].Survivor.Source | Should -Be 'Drive'
        $calls = Get-Content -LiteralPath (Join-Path $script:driveFixture 'calls.tsv')
        $calls.Count | Should -Be 2
        ($calls[0] -split "`t")[0] | Should -Be 'listremotes'
        ($calls[1] -split "`t")[0] | Should -Be 'lsjson'
        ($calls[1] -split "`t")[1] | Should -BeExactly 'cloudfixture,type=drive,use_trash=true:'
        $calls[1] -split "`t" | Should -Contain '--fast-list'
        $calls[1] -split "`t" | Should -Contain '--tpslimit'
        $calls[1] -split "`t" | Should -Contain '--low-level-retries'
        $calls[1] -split "`t" | Should -Contain '--retries'
        (Join-Path $script:driveFixture 'state') | Should -Not -Exist
    }

    It 'compares Drive plans from one listing and keeps HTML-like paths inert in the offline explorer' {
        $script:driveWeak.Path = 'copy</script><script>window.untrusted=true</script>.txt'
        Write-TestDriveInventory -Items @($script:driveStrong, $script:driveWeak) -Path (Join-Path $script:driveFixture 'inventory.json')
        $state = Join-Path $script:driveFixture 'state'
        $preview = Invoke-DedupAutoPilot -AutoStrategy Compare -DriveRemote 'cloudfixture:' -MinSizeMB 0 `
            -StateDirectory $state -ExportReport -ReportFormat Html -OutputDir $script:driveFixture
        $html = [IO.File]::ReadAllText($preview.ScanReportPath)
        $html | Should -Not -Match '<script>window.untrusted'
        $html | Should -Match 'Content-Security-Policy'
        $html | Should -Not -Match 'innerHTML'
        $json = [regex]::Match($html, '(?s)id="inventory">(.*?)</script>').Groups[1].Value
        $model = ConvertFrom-Json $json
        $model.groups[0].copies.path | Should -Contain ('cloudfixture:' + $script:driveWeak.Path)
        $model.groups[0].drive | Should -BeExactly '4'
        ($preview.Comparison | Where-Object Strategy -EQ TrashOnly).DriveTrashBytes | Should -Be 4
        ($preview.Comparison | Where-Object Strategy -EQ SmartTrash).DriveTrash | Should -Be 1
        @(Get-Content -LiteralPath (Join-Path $script:driveFixture 'calls.tsv')).Count | Should -Be 2
        $state | Should -Not -Exist
    }

    It 'forwards the CSV format through AutoPilot and guards spreadsheet-like Drive paths' {
        [IO.File]::WriteAllText((Join-Path $script:driveFixture 'remotes.json'),
            '[{"name":"@cloudfixture","type":"drive","source":"file"}]')
        $reports = Join-Path $script:driveFixture 'reports'
        $launcher = Join-Path $PSScriptRoot '../DedupMaster.ps1'
        $preview = & $launcher -AutoMode -AutoStrategy AuditOnly -DriveRemote '@cloudfixture:' -MinSizeMB 0 `
            -StateDirectory (Join-Path $script:driveFixture 'state') -ExportReport -ReportFormat Csv -OutputDir $reports

        $preview.DryRun | Should -BeTrue
        $preview.PlanPath | Should -Exist
        $preview.ScanReportPath | Should -Match 'Dedup_Scan_.*\.csv$'
        $rows = @(Import-Csv -LiteralPath $preview.ScanReportPath)
        $rows.Count | Should -Be 2
        $rows.Path | Should -Contain "'@cloudfixture:strong file.txt"
        $rows.Path | Should -Contain "'@cloudfixture:weak.txt"
        (Join-Path $script:driveFixture 'state') | Should -Not -Exist
    }

    It 'reads lowercase rclone hash names and preserves a literal ISO date filename' {
        $script:driveStrong.Hashes = @{
            sha256 = $script:driveStrong.Hashes['SHA-256'].ToLowerInvariant()
            md5 = $script:driveStrong.Hashes.MD5.ToLowerInvariant()
        }
        $script:driveWeak.Hashes = @{ md5 = $script:driveWeak.Hashes.MD5.ToLowerInvariant() }
        $script:driveWeak.Path = '2024-01-02T03:04:05.001Z'
        Write-TestDriveInventory -Items @($script:driveStrong, $script:driveWeak) -Path (Join-Path $script:driveFixture 'inventory.json')
        [IO.File]::WriteAllText((Join-Path $script:driveFixture 'stat-strong file.txt.json'),
            (ConvertTo-Json -InputObject $script:driveStrong))
        $scan = Invoke-DedupScan -DriveRemote 'cloudfixture:' -MinSizeMB 0 -StateDirectory $script:driveFixture
        $scan.Groups.Count | Should -Be 1
        $scan.Groups[0].Entries.FullPath | Should -Contain 'cloudfixture:2024-01-02T03:04:05.001Z'
        $scan.Groups[0].Id | Should -Match '^4\|SHA256\|'
        $stat = & $script:scanModule { Get-DedupDriveStat -Path 'cloudfixture:strong file.txt' }
        $stat.MD5 | Should -BeExactly $script:driveStrong.Hashes.md5.ToUpperInvariant()
        $stat.SHA256 | Should -BeExactly $script:driveStrong.Hashes.sha256.ToUpperInvariant()
    }

    It 'does not downgrade a malformed server SHA-256 digest to MD5' {
        $script:driveStrong.Hashes['SHA-256'] = 'truncated'
        Write-TestDriveInventory -Items @($script:driveStrong, $script:driveWeak) -Path (Join-Path $script:driveFixture 'inventory.json')
        $scan = Invoke-DedupScan -DriveRemote 'cloudfixture:' -MinSizeMB 0 -StateDirectory $script:driveFixture
        $scan.Statistics.DriveIndexed | Should -Be 1
        $scan.Groups.Count | Should -Be 0
    }

    It 'blocks trash when a second same-name object appears even if stat returns the original ID' {
        $state = Join-Path $script:driveFixture 'state'
        $scan = Invoke-DedupScan -DriveRemote 'cloudfixture:' -StateDirectory $state -MinSizeMB 0 -KeepPolicy Oldest
        $scan.Groups[0].Survivor.DriveId | Should -Be 'strong-id'
        $alias = $script:driveWeak | ConvertTo-Json -Compress | ConvertFrom-Json -AsHashtable
        $alias.ID = 'late-collision'
        $alias.Hashes = @{}
        Write-TestDriveInventory -Items @($script:driveStrong, $script:driveWeak, $alias) `
            -Path (Join-Path $script:driveFixture 'inventory.json')
        {
            Invoke-DedupAutoPilot -Scan $scan -AutoStrategy TrashOnly -KeepPolicy Oldest -OutputDir $script:driveFixture `
                -StateDirectory $state -Live -ExecutionToken EXECUTE
        } | Should -Throw '*SAFETY_ABORT_DRIFT*ambiguous*'
        $calls = Get-Content -LiteralPath (Join-Path $script:driveFixture 'calls.tsv')
        @($calls | Where-Object { $_ -match '^lsjson\t.*--stat' }).Count | Should -Be 2
        @($calls | Where-Object { $_ -match '^deletefile\t' }).Count | Should -Be 0
        $scan.Groups[0].Entries.Deleted | Should -Not -Contain $true
    }

    It 'journals the verified Drive Trash action and never retries deletefile by name' {
        $state = Join-Path $script:driveFixture 'state'
        $result = Invoke-DedupAutoPilot -DriveRemote 'cloudfixture:' -MinSizeMB 0 -AutoStrategy TrashOnly `
            -KeepPolicy Oldest -OutputDir $script:driveFixture -StateDirectory $state -Live -ExecutionToken EXECUTE
        $result.Results.Count | Should -Be 1
        $events = @(Get-Content -LiteralPath $result.WalPath | ConvertFrom-Json)
        $events.Phase | Should -Be @('INTENT','COMMITTED')
        $events[0].DriveId | Should -Be 'weak-id'
        $calls = Get-Content -LiteralPath (Join-Path $script:driveFixture 'calls.tsv')
        @($calls | Where-Object { $_ -match '^lsjson\t.*--stat' }).Count | Should -Be 2
        @($calls | Where-Object { $_ -match '^deletefile\t' }).Count | Should -Be 1
        $calls[-1] | Should -Match '^deletefile\t.*--drive-use-trash=true\t.*--retries\t1\t'
    }

    It 'checks stat with hashes and sends removals exclusively to Google Drive Trash' {
        $entry = & $script:scanModule { Get-DedupDriveStat -Path 'cloudfixture:weak.txt' }
        $entry.DriveId | Should -Be 'weak-id'
        $entry.MD5 | Should -Be $script:driveWeak.Hashes.MD5
        & $script:scanModule { Remove-DedupDriveToTrash -Path 'cloudfixture:weak.txt' -ExpectedId 'weak-id' -Confirm:$false }
        $calls = Get-Content -LiteralPath (Join-Path $script:driveFixture 'calls.tsv')
        $stat = @($calls | Where-Object { $_ -like "lsjson`t*--stat*" })
        $stat.Count | Should -Be 1
        @($calls | Where-Object { $_ -like "lsjson`t*--max-depth`t1*" }).Count | Should -Be 1
        $stat[0] -split "`t" | Should -Contain '--stat'
        $stat[0] -split "`t" | Should -Contain '--hash'
        $trash = @($calls | Where-Object { $_ -like "deletefile`t*" })
        $trash.Count | Should -Be 1
        $trash[0] -split "`t" | Should -Contain '--drive-use-trash=true'
        Get-Content -LiteralPath (Join-Path $script:driveFixture 'trashed.txt') |
            Should -BeExactly 'cloudfixture,type=drive,use_trash=true:weak.txt'
    }

    It 'refuses a Drive action when the <Changed> remote checksum drifts' -ForEach @(
        @{ Changed = 'survivor' }, @{ Changed = 'target' }
    ) {
        $state = Join-Path $script:driveFixture 'state'
        $scan = Invoke-DedupScan -DriveRemote 'cloudfixture:' -MinSizeMB 0 -StateDirectory $state -KeepPolicy DriveFirst
        $group = $scan.Groups[0]
        $entry = if ($Changed -eq 'survivor') { $group.Survivor } else {
            $group.Entries | Where-Object DriveId -NE $group.Survivor.DriveId
        }
        $leaf = $entry.FullPath.Substring('cloudfixture:'.Length)
        $stat = Join-Path $script:driveFixture "stat-$leaf.json"
        $changed = Get-Content -Raw -LiteralPath $stat | ConvertFrom-Json -AsHashtable
        $changed.Hashes.MD5 = 'C4CA4238A0B923820DCC509A6F75849B'
        [IO.File]::WriteAllText($stat, (ConvertTo-Json -Compress -InputObject $changed))
        {
            Invoke-DedupAutoPilot -Scan $scan -AutoStrategy TrashOnly -KeepPolicy DriveFirst -OutputDir $script:driveFixture -StateDirectory $state -Live -ExecutionToken EXECUTE
        } | Should -Throw '*SAFETY_ABORT_DRIFT*'
        $calls = Get-Content -LiteralPath (Join-Path $script:driveFixture 'calls.tsv')
        @($calls | Where-Object { $_ -like "deletefile`t*" }).Count | Should -Be 0
        @($calls | Where-Object { $_ -like "lsjson`tcloudfixture,type=drive,use_trash=true:$leaf`t*--stat*" }).Count | Should -Be 1
        $group.Entries.Deleted | Should -Not -Contain $true
    }

    It 'refuses to quarantine a local duplicate when its Drive survivor checksum drifts' {
        $state = Join-Path $script:driveFixture 'state'
        $local = Join-Path $script:driveFixture 'local.txt'
        [IO.File]::WriteAllText($local, 'same')
        $scan = Invoke-DedupScan -DriveRemote 'cloudfixture:' -LocalPaths $local -MinSizeMB 0 -StateDirectory $state -KeepPolicy DriveFirst
        $entry = $scan.Groups[0].Survivor
        $entry.Source | Should -Be 'Drive'
        $leaf = $entry.FullPath.Substring('cloudfixture:'.Length)
        $stat = Join-Path $script:driveFixture "stat-$leaf.json"
        $changed = Get-Content -Raw -LiteralPath $stat | ConvertFrom-Json -AsHashtable
        $changed.Hashes.MD5 = 'C4CA4238A0B923820DCC509A6F75849B'
        [IO.File]::WriteAllText($stat, (ConvertTo-Json -Compress -InputObject $changed))
        {
            Invoke-DedupAutoPilot -Scan $scan -AutoStrategy QuarantineOnly -KeepPolicy DriveFirst -OutputDir $script:driveFixture -StateDirectory $state -Live -ExecutionToken EXECUTE
        } | Should -Throw '*SAFETY_ABORT_DRIFT*'
        [IO.File]::ReadAllText($local) | Should -BeExactly 'same'
        $scan.Groups[0].Entries.Deleted | Should -Not -Contain $true
    }

    It 'excludes duplicate Drive paths even when one object has no usable checksum' {
        $ambiguousJson = ConvertTo-Json -Compress -InputObject @{
            Path = $script:driveWeak.Path; ID = 'other-id'; Size = 30; IsDir = $false
            ModTime = $script:driveWeak.ModTime; Hashes = @{}
        }
        $strongJson = ConvertTo-Json -Compress -InputObject $script:driveStrong
        $weakJson = ConvertTo-Json -Compress -InputObject $script:driveWeak
        [IO.File]::WriteAllText((Join-Path $script:driveFixture 'inventory.json'), "[`n$strongJson,`n$weakJson,`n$ambiguousJson`n]`n")
        $scan = Invoke-DedupScan -DriveRemote 'cloudfixture:' -MinSizeMB 0 -StateDirectory $script:driveFixture
        $scan.Statistics.DriveIndexed | Should -Be 1
        $scan.Groups.Count | Should -Be 0
    }

    It 'excludes a Drive object reported under multiple paths' {
        $weakJson = ConvertTo-Json -Compress -InputObject $script:driveWeak
        $alias = ConvertFrom-Json -InputObject $weakJson -AsHashtable
        $alias.Path = 'protected/alias.txt'
        $aliasJson = ConvertTo-Json -Compress -InputObject $alias
        $strongJson = ConvertTo-Json -Compress -InputObject $script:driveStrong
        [IO.File]::WriteAllText((Join-Path $script:driveFixture 'inventory.json'), "[`n$strongJson,`n$weakJson,`n$aliasJson`n]`n")
        $scan = Invoke-DedupScan -DriveRemote 'cloudfixture:' -MinSizeMB 0 -StateDirectory $script:driveFixture `
            -ProtectedPaths 'cloudfixture:protected'
        $scan.Statistics.DriveIndexed | Should -Be 1
        $scan.Groups.Count | Should -Be 0
    }

    It 'excludes a Drive object even when its second path is filtered by extension' {
        $alias = $script:driveWeak | ConvertTo-Json -Compress | ConvertFrom-Json -AsHashtable
        $alias.Path = 'protected/alias.skip'
        Write-TestDriveInventory -Items @($script:driveStrong, $script:driveWeak, $alias) `
            -Path (Join-Path $script:driveFixture 'inventory.json')
        $scan = Invoke-DedupScan -DriveRemote 'cloudfixture:' -MinSizeMB 0 -StateDirectory $script:driveFixture `
            -ProtectedPaths 'cloudfixture:protected' -ExcludedExtensions '.skip'
        $scan.Statistics.DriveIndexed | Should -Be 1
        $scan.Groups.Count | Should -Be 0
    }

    It 'withholds MD5-only groups when SHA-256 metadata establishes an MD5 collision' {
        $otherStrong = $script:driveStrong | ConvertTo-Json -Compress | ConvertFrom-Json -AsHashtable
        $otherStrong.Path = 'other strong.txt'
        $otherStrong.ID = 'other-strong-id'
        $otherStrong.Hashes = @{ 'SHA-256' = 'B' * 64; MD5 = $script:driveStrong.Hashes.MD5 }
        $otherWeak = $script:driveWeak | ConvertTo-Json -Compress | ConvertFrom-Json -AsHashtable
        $otherWeak.Path = 'other weak.txt'
        $otherWeak.ID = 'other-weak-id'
        Write-TestDriveInventory -Items @($script:driveStrong, $otherStrong, $script:driveWeak, $otherWeak) `
            -Path (Join-Path $script:driveFixture 'inventory.json')
        $scan = Invoke-DedupScan -DriveRemote 'cloudfixture:' -MinSizeMB 0 -StateDirectory $script:driveFixture
        $scan.Statistics.DriveIndexed | Should -Be 4
        $scan.Groups.Count | Should -Be 0
    }

    It 'honors Windows separators and remote-name case in Drive protection' {
        $strong = $script:driveStrong | ConvertTo-Json -Compress | ConvertFrom-Json -AsHashtable
        $strong.Path = 'archive/private/strong file.txt'
        Write-TestDriveInventory -Items @($strong, $script:driveWeak) -Path (Join-Path $script:driveFixture 'inventory.json')
        $scan = Invoke-DedupScan -DriveRemote 'cloudfixture:' -MinSizeMB 0 -StateDirectory $script:driveFixture `
            -ProtectedPaths 'CLOUDFIXTURE:archive\private' -KeepPolicy Newest
        $scan.Groups[0].Survivor.FullPath | Should -Be 'cloudfixture:archive/private/strong file.txt'
        $scan.Groups[0].Survivor.IsProtected | Should -BeTrue
    }

    It 'blocks trash when the configured remote does not use the Google Drive backend' {
        [IO.File]::WriteAllText((Join-Path $script:driveFixture 'remotes.json'), '[{"name":"cloudfixture","type":"local","source":"file"}]')
        { & $script:scanModule { Remove-DedupDriveToTrash -Path 'cloudfixture:weak.txt' -ExpectedId 'weak-id' -Confirm:$false } } |
            Should -Throw '*SAFETY_ABORT*'
        (Get-Content -LiteralPath (Join-Path $script:driveFixture 'calls.tsv')) | Should -Not -Match '^deletefile'
    }

    It 'propagates process failures and aborts parsing on a bounded timeout' {
        $env:DEDUP_TEST_RCLONE_MODE = 'rate-limit'
        { Invoke-DedupScan -DriveRemote 'cloudfixture:' -MinSizeMB 0 -StateDirectory $script:driveFixture } |
            Should -Throw '*exit code 5*429*'
        $env:DEDUP_TEST_RCLONE_MODE = 'timeout'
        { Invoke-DedupScan -DriveRemote 'cloudfixture:' -MinSizeMB 0 -StateDirectory $script:driveFixture -DriveTimeoutSeconds 1 } |
            Should -Throw '*timed out after 1 seconds*'
        $launcher = Join-Path $PSScriptRoot '../DedupMaster.ps1'
        $scope = @{ DriveRemote = 'cloudfixture:'; StateDirectory = $script:driveFixture; DriveTimeoutSeconds = 1 }
        { & $launcher -Mode Scan @scope } | Should -Throw '*timed out after 1 seconds*'
        { & $launcher -AutoMode @scope -WhatIf } | Should -Throw '*timed out after 1 seconds*'
    }
}
