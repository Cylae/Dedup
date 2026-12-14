BeforeAll {
    Import-Module "$PSScriptRoot/../DedupMasterPro.psd1" -Force
}

Describe 'Validation before the first live operation' {
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $data = [IO.Directory]::CreateDirectory("$root\data").FullName
        $state = "$root\state"
        $script:reports = "$root\reports"
        $first = "$data\a.bin"
        $second = "$data\b.tmp"
        foreach ($file in $first, $second) { [IO.File]::WriteAllText($file, 'duplicate') }
        $script:options = @{ LocalPaths = $data; StateDirectory = $state; MinSizeMB = 0 }
        Mock Get-DedupQuarantineRoot -ModuleName DedupMasterPro { Join-Path $TestDrive '_DedupMaster_Quarantine' }
    }

    It 'rejects a conflicting final row before moving an earlier target or opening a journal' {
        [IO.File]::WriteAllText("$data\c.bin", 'duplicate')
        $scan = Invoke-DedupScan @options
        InModuleScope DedupMasterPro -Parameters @{ Scan = $scan; State = $state } {
            $plan = @(Get-DedupActionPlan -Scan $Scan -Strategy QuarantineOnly)
            $plan.Count | Should -Be 2
            $batch = @{ Scan = $Scan; Plan = $plan; StateDirectory = $State; Live = $true; ExecutionToken = 'EXECUTE' }
            $plan[1].SurvivorPath = $plan[0].TargetPath
            { Invoke-DedupActionBatch @batch } | Should -Throw '*survivor cannot also be a target*'
            $plan[1] = $plan[0]
            { Invoke-DedupActionBatch @batch } | Should -Throw '*targeted more than once*'
        }
        @(Get-ChildItem -LiteralPath $data -File).Count | Should -Be 3
        $scan.Groups[0].Entries.Deleted | Should -Not -Contain $true
        $state | Should -Not -Exist
    }

    It 'applies new extension exclusions to either endpoint of a reused scan' {
        $scan = Invoke-DedupScan @options
        $auto = @{ Scan = $scan; AutoStrategy = 'QuarantineOnly'; StateDirectory = $state }
        $plan = (Invoke-DedupAutoPilot @auto).Plan
        $plan.Count | Should -Be 1
        (Invoke-DedupAutoPilot @auto -ExcludedExtensions 'TMP').Plan.Count | Should -Be 0
        $null = Invoke-DedupMaster -Mode Configure -StateDirectory $state -ExcludedExtensions '.Bin' -Live -ExecutionToken EXECUTE
        (Invoke-DedupAutoPilot @auto -Live -ExecutionToken EXECUTE -OutputDir $reports).Plan.Count | Should -Be 0
        InModuleScope DedupMasterPro -Parameters @{ Scan = $scan; Plan = $plan; State = $state } {
            { Invoke-DedupActionBatch -Scan $Scan -Plan $Plan -Live -ExecutionToken EXECUTE -StateDirectory $State } |
                Should -Throw '*excluded extension*'
        }
        $first | Should -Exist
        $second | Should -Exist
        $scan.Groups[0].Entries.Deleted | Should -Not -Contain $true
    }

    It 'excludes the entire inode when a peer outside the scan has a blocked extension' {
        $null = New-Item -ItemType HardLink -Path "$root\external.BAK" -Target $second
        $scan = Invoke-DedupScan @options
        $scan.Groups.Count | Should -Be 1
        (Invoke-DedupScan @options -ExcludedExtensions 'bak').Groups.Count | Should -Be 0
        $preview = Invoke-DedupAutoPilot -Scan $scan -StateDirectory $state -AutoStrategy QuarantineOnly -ExcludedExtensions 'bak'
        $preview.Plan.Count | Should -Be 0
    }

    It 'stops when the reviewed menu target becomes protected instead of switching targets' {
        $responses = [Collections.Generic.Queue[string]]::new([string[]]@('3','4','','EXECUTE','q'))
        Mock Show-DedupConsoleDashboard -ModuleName DedupMasterPro {}
        Mock Read-Host -ModuleName DedupMasterPro {
            if (!$responses.Count) { return 'q' }
            $answer = $responses.Dequeue()
            if ($answer -eq 'EXECUTE') {
                $report = Get-ChildItem -LiteralPath $reports -Filter 'Dedup_AutoPlan_*.csv'
                $row = Import-Csv -LiteralPath $report.FullName
                $null = Invoke-DedupMaster -Mode Configure -StateDirectory $state -ProtectedPaths $row.TargetPath -Live -ExecutionToken EXECUTE
            }
            return $answer
        }
        Invoke-DedupMaster @options -Mode Menu -Live -OutputDir $reports 6>$null 3>&1 | Should -Match 'SAFETY_ABORT: Protected target'
        @(Get-ChildItem -LiteralPath $reports -Filter 'Dedup_AutoPlan_*.csv').Count | Should -Be 1
        $first | Should -Exist
        $second | Should -Exist
        (Join-Path $state 'manifests') | Should -Not -Exist
    }
}

Describe 'Batch identity and capacity rules' {
    It 'preserves case-sensitive Drive paths and IDs and rejects repeated object identities' {
        InModuleScope DedupMasterPro {
            $entries = @(foreach ($name in 'Copy','copy','other') {
                [pscustomobject]@{
                    Source = 'Drive'; FullPath = "remote:$name"; DriveId = $name; Deleted = $false
                    SizeBytes = 10L; SHA256 = 'A' * 64; LinkCount = 1; IsProtected = $false
                }
            })
            $group = [pscustomobject]@{ Id = 'drive'; Entries = $entries }
            $scan = [pscustomobject]@{ Groups = @($group) }
            $plan = @(foreach ($target in $entries[1..2]) {
                ConvertTo-DedupPlanRow -Group $group -Survivor $entries[0] -Target $target -Action TrashDrive
            })
            $resolved = @(Resolve-DedupBatchPlan -Scan $scan -Plan $plan)
            $resolved.Count | Should -Be 2
            $resolved[0].Target.DriveId | Should -BeExactly 'copy'
            $entries[2].DriveId = 'copy'
            { Resolve-DedupBatchPlan -Scan $scan -Plan $plan } | Should -Throw '*targeted more than once*'
        }
    }

    It 'reserves hardlink capacity across all rows without changing the scan' {
        InModuleScope DedupMasterPro {
            $entries = @(foreach ($name in 'a','b','c') {
                $path = "C:\$name.bin"
                [pscustomobject]@{
                    Source = 'Local'; FullPath = $path; InodeKey = $name; Deleted = $false
                    SizeBytes = 10L; SHA256 = 'A' * 64; LinkCount = 1; IsProtected = $false
                    FileSystem = 'NTFS'; VolumeRoot = 'C:\'; VolumeSerialNumber = 1
                    PeerPaths = @($path); InScopePeerPaths = @($path); IsPeerGraphComplete = $true
                }
            })
            $entries[0].LinkCount = 1022
            $group = [pscustomobject]@{ Id = 'local'; Entries = $entries }
            $scan = [pscustomobject]@{ Groups = @($group) }
            $plan = @(foreach ($target in $entries[1..2]) {
                ConvertTo-DedupPlanRow -Group $group -Survivor $entries[0] -Target $target -Action HardlinkLocal
            })
            $plan[0].TargetPath = $plan[0].TargetPath.ToUpperInvariant()
            @(Resolve-DedupBatchPlan -Scan $scan -Plan @($plan[0])).Count | Should -Be 1
            { Resolve-DedupBatchPlan -Scan $scan -Plan $plan } | Should -Throw '*link limit*'
            $entries[0].LinkCount | Should -Be 1022
            $plan[1].PeerCount = 2
            { Resolve-DedupBatchPlan -Scan $scan -Plan $plan } | Should -Throw '*peer count differs*'
        }
    }
}
