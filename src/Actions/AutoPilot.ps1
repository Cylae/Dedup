function Export-DedupPlan {
    param([object[]]$Plan, [string]$Strategy, [string]$OutputDir, [string[]]$CloudRoots)

    $directory = Resolve-DedupOutputDirectory -OutputDir $OutputDir -CloudRoots $CloudRoots
    $stamp = "$(Get-DedupTimestamp)_$([guid]::NewGuid().ToString('N'))"
    $path = Join-Path $directory "Dedup_AutoPlan_${Strategy}_$stamp.csv"
    $columns = 'GroupId,Action,TargetSource,TargetPath,SurvivorSource,SurvivorPath,SizeBytes,PeerCount,PotentialReclaimableBytes,HardlinkReclaimableLogicalBytes'
    Write-DedupReportFile -Path $path -CloudRoots $CloudRoots -Data $Plan -Content {
        param($writer, $plan)
        if ($Plan.Count) {
            $Plan | ForEach-Object {
                $display = $_.PSObject.Copy()
                foreach ($name in 'TargetPath','SurvivorPath','GroupId') {
                    if ($display.$name -match '^[\t\r\n]|^\s*[=+@-]') { $display.$name = "'" + $display.$name }
                }
                $display
            } | ConvertTo-Csv -NoTypeInformation | ForEach-Object { $writer.WriteLine($_) }
        } else { $writer.WriteLine($columns) }
    }
    return $path
}

function Compare-DedupStrategy {
    param([hashtable]$PlanOptions)

    foreach ($strategy in 'HardlinkOnly','SmartQuarantine','SmartTrash','QuarantineOnly','TrashOnly') {
        $summary = [pscustomobject]@{
            Strategy = $strategy
            Actions = 0
            Hardlinks = 0
            LocalRemovals = 0
            DriveTrash = 0
            HardlinkBytes = 0L
            LocalRemovalBytes = 0L
            DriveTrashBytes = 0L
        }
        # Stream the real planner one strategy at a time. Never retain five full plans.
        Get-DedupActionPlan @PlanOptions -Strategy $strategy | ForEach-Object {
            $summary.Actions++
            $row = $_
            switch ($row.Action) {
                'HardlinkLocal' { $summary.Hardlinks++; $summary.HardlinkBytes += $row.HardlinkReclaimableLogicalBytes }
                'QuarantineLocal' { $summary.LocalRemovals++; $summary.LocalRemovalBytes += $row.PotentialReclaimableBytes }
                'TrashDrive' { $summary.DriveTrash++; $summary.DriveTrashBytes += $row.PotentialReclaimableBytes }
                default { throw "Unknown plan action: $($row.Action)" }
            }
        }
        $summary
    }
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
    Compare previews all five cleanup strategies using one scan. It never accepts Live.
    Use ExportReport with ReportFormat Html for an interactive offline scan report.
    .EXAMPLE
    Invoke-DedupAutoPilot -AutoStrategy HardlinkOnly -LocalPaths 'D:\Videos' -OutputDir 'C:\Reports'
    .EXAMPLE
    Invoke-DedupAutoPilot -AutoStrategy QuarantineOnly -LocalPaths 'D:\Videos' -Live -ExecutionToken EXECUTE
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        $Scan,
        [Alias('Strategy')][ValidateSet('HardlinkOnly', 'SmartQuarantine', 'SmartTrash', 'QuarantineOnly', 'TrashOnly', 'AuditOnly', 'Compare')][string]$AutoStrategy = 'AuditOnly',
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
        [ValidateSet('Json','Csv','Html')][string]$ReportFormat
    )

    if ($AutoStrategy -eq 'Compare' -and $Live) {
        throw 'Compare is read-only. Omit Live and choose a specific strategy for a separate execution.'
    }
    if ($PSBoundParameters.ContainsKey('Scan') -and !$Scan) {
        throw 'SAFETY_ABORT: Scan cannot be empty. Omit it to start a new scan.'
    }
    if ($Scan -and ($PSBoundParameters.ContainsKey('LocalPaths') -or $PSBoundParameters.ContainsKey('DriveRemote'))) {
        throw 'SAFETY_ABORT: Choose an existing Scan or new scan roots. Roots cannot narrow an existing scan.'
    }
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
    $extensions = @($config.ExcludedExtensions) + @(ConvertTo-DedupExtension -Extensions $ExcludedExtensions)
    $planOptions = @{
        Scan = $Scan
        KeepPolicy = $KeepPolicy
        ExcludedExtensions = $extensions
        ProtectedPaths = $ProtectedPaths
        AllowPeerRemoval = $AllowPeerRemoval
    }
    if ($AutoStrategy -eq 'Compare') {
        $comparison = @(Compare-DedupStrategy -PlanOptions $planOptions)
        $comparisonPath = $null
        if (!$WhatIfPreference -and ($ExportReport -or $OutputDir)) {
            $directory = Resolve-DedupOutputDirectory -OutputDir $OutputDir -CloudRoots $cloudRoots
            $candidate = Join-Path $directory "Dedup_Comparison_$(Get-DedupTimestamp).csv"
            if ($PSCmdlet.ShouldProcess($candidate, 'Export strategy comparison')) {
                Write-DedupReportFile -Path $candidate -CloudRoots $cloudRoots -Data $comparison -Content {
                    param($writer, $comparison)
                    $comparison | ConvertTo-Csv -NoTypeInformation | ForEach-Object { $writer.WriteLine($_) }
                }
                $comparisonPath = $candidate
            }
        }
        return [pscustomobject]@{
            DryRun = $true; Comparison = $comparison; ComparisonPath = $comparisonPath; ScanReportPath = $scanReportPath
            Plan = @(); Results = @(); WalPath = $null; PlanPath = $null
            ScanSnapshotPath = $null; ScanSnapshotError = $null
        }
    }
    $plan = @(Get-DedupActionPlan @planOptions -Strategy $AutoStrategy)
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
        ExcludedExtensions = $extensions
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
