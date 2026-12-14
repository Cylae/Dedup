BeforeAll {
    Import-Module "$PSScriptRoot/../DedupMasterPro.psd1" -Force

    function Read-ExplorerInventory {
        param([string]$Path)
        $html = [IO.File]::ReadAllText($Path, [Text.UTF8Encoding]::new($false,$true))
        $match = [regex]::Match($html, '(?s)<script type="application/json" id="inventory">(.*?)</script>')
        $match.Success | Should -BeTrue
        ConvertFrom-Json -InputObject $match.Groups[1].Value -AsHashtable
    }
}

Describe 'Offline scan explorer and strategy comparison' {
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $data = [IO.Directory]::CreateDirectory("$root\data").FullName
        $first = "$data\a.txt"
        $second = "$data\b.txt"
        [IO.File]::WriteAllText($first, 'same')
        [IO.File]::WriteAllText($second, 'same')
        $script:options = @{ LocalPaths = $data; MinSizeMB = 0; StateDirectory = "$root\state" }
        $script:reports = "$root\reports"
    }

    It 'uses the real planner for all strategies without rescanning or changing a supplied scan' {
        $scan = Invoke-DedupScan @options
        $before = ConvertTo-Json $scan -Depth 20 -Compress
        Mock Invoke-DedupScan -ModuleName DedupMasterPro { throw 'Unexpected scan' }
        Mock Invoke-DedupActionBatch -ModuleName DedupMasterPro { throw 'Unexpected execution' }
        $preview = Invoke-DedupAutoPilot -Scan $scan -StateDirectory $options.StateDirectory -AutoStrategy Compare
        $preview.DryRun | Should -BeTrue
        $preview.Comparison.Count | Should -Be 5
        $preview.ComparisonPath | Should -BeNullOrEmpty
        $preview.Plan.Count | Should -Be 0
        ($preview.Comparison | Where-Object Strategy -EQ HardlinkOnly).HardlinkBytes | Should -Be 4
        ($preview.Comparison | Where-Object Strategy -EQ QuarantineOnly).LocalRemovalBytes | Should -Be 4
        ($preview.Comparison | Where-Object Strategy -EQ TrashOnly).Actions | Should -Be 0
        $protected = Invoke-DedupAutoPilot -Scan $scan -StateDirectory $options.StateDirectory -AutoStrategy Compare -ProtectedPaths $first
        ($protected.Comparison | Where-Object Strategy -EQ HardlinkOnly).Actions | Should -Be 0
        ($protected.Comparison | Where-Object Strategy -EQ QuarantineOnly).LocalRemovalBytes | Should -Be 4
        $excluded = Invoke-DedupAutoPilot -Scan $scan -StateDirectory $options.StateDirectory -AutoStrategy Compare -ExcludedExtensions txt
        ($excluded.Comparison | Measure-Object Actions -Sum).Sum | Should -Be 0
        (ConvertTo-Json $scan -Depth 20 -Compress) | Should -BeExactly $before
        $options.StateDirectory | Should -Not -Exist
    }

    It 'shows protected survivors, all peer paths and precise local savings through the launcher' {
        $peer = Join-Path $data ("$([char]0xe9) [archive] & copy.txt")
        $null = New-Item -ItemType HardLink -Path $peer -Target $second
        $cli = "$PSScriptRoot/../DedupMaster.ps1"
        $result = & $cli @options -AutoMode -AutoStrategy Compare -ProtectedPaths $first -ExportReport `
            -ReportFormat Html -OutputDir $reports -AllowPeerRemoval
        $result.ScanReportPath | Should -Match '\.html$'
        $result.ComparisonPath | Should -Match 'Dedup_Comparison_.*\.csv$'
        $rows = @(Import-Csv -LiteralPath $result.ComparisonPath)
        $rows.Count | Should -Be 5
        ($rows | Where-Object Strategy -EQ HardlinkOnly).Actions | Should -Be '0'
        ($rows | Where-Object Strategy -EQ SmartQuarantine).LocalRemovalBytes | Should -Be '4'
        $model = Read-ExplorerInventory -Path $result.ScanReportPath
        $model.groups.Count | Should -Be 1
        $group = $model.groups[0]
        $group.local | Should -BeExactly '4'
        $group.drive | Should -BeExactly '0'
        ($group.copies | Where-Object keep).path | Should -BeExactly $first
        ($group.copies | Where-Object keep).protected | Should -BeTrue
        ($group.copies | Where-Object links -EQ 2).peers | Should -Contain $peer
        $options.StateDirectory | Should -Not -Exist
        $second | Should -Exist
        [IO.File]::Exists($peer) | Should -BeTrue
    }

    It 'does not scan or create reports when live comparison is attempted' {
        Mock Invoke-DedupScan -ModuleName DedupMasterPro { throw 'Unexpected scan' }
        { Invoke-DedupAutoPilot @options -AutoStrategy Compare -Live -ExecutionToken EXECUTE -OutputDir $reports } |
            Should -Throw '*Compare is read-only*'
        $reports | Should -Not -Exist
    }

    It 'keeps WhatIf in memory and emits valid reports for zero groups' {
        $settings = @{ AutoStrategy = 'Compare'; ReportFormat = 'Html'; OutputDir = $reports; ExportReport = $true }
        $memory = Invoke-DedupAutoPilot @options @settings -WhatIf
        $memory.Comparison.Count | Should -Be 5
        $reports | Should -Not -Exist
        [IO.File]::WriteAllText($second, 'edit')
        $result = Invoke-DedupAutoPilot @options @settings
        (Read-ExplorerInventory -Path $result.ScanReportPath).groups.Count | Should -Be 0
        ($result.Comparison | Measure-Object Actions -Sum).Sum | Should -Be 0
    }

    It 'never prompts for execution when comparing in a live menu' {
        $answers = [Collections.Generic.Queue[string]]::new([string[]]@('3','7','q'))
        Mock Read-Host -ModuleName DedupMasterPro { if ($answers.Count) { $answers.Dequeue() } else { 'q' } }
        Mock Show-DedupConsoleDashboard -ModuleName DedupMasterPro {}
        $messages = Invoke-DedupMaster @options -Mode Menu -Live 6>&1 | Out-String
        $messages | Should -Match 'Logical estimates only'
        Should -Invoke Read-Host -ModuleName DedupMasterPro -Times 0 -Exactly -ParameterFilter { $Prompt -match 'EXECUTE' }
        $options.StateDirectory | Should -Not -Exist
    }

    It 'removes unpublished data on cancellation without replacing an earlier report' {
        $scan = Invoke-DedupScan @options
        InModuleScope DedupMasterPro -Parameters @{ Scan = $scan; Directory = $reports } {
            $path = Join-Path $Directory 'manual.html'
            $null = [IO.Directory]::CreateDirectory($Directory)
            [IO.File]::WriteAllText($path, 'old')
            $cancelled = [Threading.CancellationToken]::new($true)
            { Write-DedupScanHtml -Path $path -Scan $Scan -CloudRoots @() -CancellationToken $cancelled } | Should -Throw
            [IO.File]::ReadAllText($path) | Should -BeExactly 'old'
            @(Get-ChildItem -LiteralPath $Directory -Force).Count | Should -Be 1
        }
    }
}
