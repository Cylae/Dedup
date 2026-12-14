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
    $plan = @(Get-DedupActionPlan -ExcludedExtensions $extensions -Scan $Scan -Strategy $AutoStrategy -KeepPolicy $KeepPolicy -ProtectedPaths $ProtectedPaths -AllowPeerRemoval:$AllowPeerRemoval)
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
