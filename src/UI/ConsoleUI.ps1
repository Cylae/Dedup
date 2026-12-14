function Show-DedupConsoleDashboard {
    param([string[]]$CloudRoots, [bool]$Live)

    $mode = if ($Live) { 'LIVE' } else { 'DRY RUN' }
    Write-Information "DedupMaster Pro 3.1  [$mode]" -InformationAction Continue
    try {
        $topology = Get-DedupStorageTopology -CloudRoots $CloudRoots
        foreach ($volume in $topology.Drives | Sort-Object DriveLetter) {
            if ($volume.IsCloud) {
                Write-Information "$($volume.Path)  [CLOUD MOUNT EXCLUDED]  $($volume.VolumeLabel)" -InformationAction Continue
                continue
            }
            if (-not $volume.TotalBytes -or $null -eq $volume.FreeBytes) { continue }
            $ratio = [Math]::Clamp(1 - ($volume.FreeBytes / $volume.TotalBytes), 0.0, 1.0)
            $filled = [int][Math]::Round($ratio * 20)
            $bar = ('#' * $filled) + ('.' * (20 - $filled))
            $label = "{0}  [{1}] {2:P0} used  {3} free / {4}  {5} {6}" -f
                $volume.Path, $bar, $ratio, (Format-DedupIecSize $volume.FreeBytes), (Format-DedupIecSize $volume.TotalBytes), $volume.FileSystem, $volume.VolumeLabel
            Write-Information $label -InformationAction Continue
        }
    } catch {
        Write-Warning $_.Exception.Message
    }
}

function Read-DedupScope {
    param([string[]]$LocalPaths, [string]$DriveRemote)

    $scope = @{}
    if ($LocalPaths) { $scope.LocalPaths = $LocalPaths }
    if ($DriveRemote) { $scope.DriveRemote = $DriveRemote }
    if ($scope.Count) { return $scope }

    $paths = [System.Collections.Generic.List[string]]::new()
    do {
        $path = ([string](Read-Host 'Local folder to scan (blank ends the list)')).Trim().Trim('"')
        if ($path) { $paths.Add($path) }
    } while ($path)
    $remote = ([string](Read-Host 'Google Drive rclone remote (blank skips Drive)')).Trim()
    if ($remote) { $scope.DriveRemote = $remote }
    if ($paths.Count -or $remote) { $scope.LocalPaths = $paths.ToArray() }
    if (-not $scope.Count) { throw 'Enter at least one local folder or a Drive remote.' }
    $scope
}

function Show-DedupConsoleResult {
    param([object]$Result, [string[]]$Property)

    if ($null -eq $Result) { return }
    if ($Property) { $Result = $Result | Select-Object -Property $Property }
    Write-Information ($Result | Format-List | Out-String -Width 180) -InformationAction Continue
}

function Invoke-DedupConsoleMenu {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [switch]$Live,
        [string]$StateDirectory,
        [System.Collections.IDictionary]$Config,
        [string]$OutputDir,
        [string[]]$LocalPaths,
        [string]$DriveRemote,
        [ValidateRange(0.0, 8796093022207.0)][double]$MinSizeMB,
        [ValidateSet('Newest','Oldest','LocalFirst','DriveFirst','ShortestPath')][string]$KeepPolicy,
        [ValidateSet('Quarantine','RecycleBin')][string]$LocalDeleteMode,
        [string[]]$ProtectedPaths,
        [string[]]$ExcludedExtensions,
        [string[]]$CustomCloudExclusions,
        [switch]$IncludeEmpty,
        [ValidateRange(1, 86400)][int]$DriveTimeoutSeconds = 3600,
        [ValidateSet('Json','Csv','Html')][string]$ReportFormat = 'Json',
        [switch]$ExportReport
    )

    if (-not $Config) { $Config = Get-DedupConfig -StateDirectory $StateDirectory -CustomCloudExclusions $CustomCloudExclusions }
    $Config = [ordered]@{} + $Config
    if ($PSBoundParameters.ContainsKey('MinSizeMB')) { $Config.MinSizeMB = $MinSizeMB }
    if ($KeepPolicy) { $Config.KeepPolicy = $KeepPolicy }
    if ($LocalDeleteMode) { $Config.LocalDeleteMode = $LocalDeleteMode }
    $Config.ProtectedPaths = @($Config.ProtectedPaths) + ($ProtectedPaths ?? @())
    $Config.ExcludedExtensions = @($Config.ExcludedExtensions) + ($ExcludedExtensions ?? @())
    $Config.CustomCloudExclusions = @($Config.CustomCloudExclusions) + ($CustomCloudExclusions ?? @())
    $cloudRoots = @(Get-DedupCloudRoots -CustomCloudExclusions $Config.CustomCloudExclusions)
    $StateDirectory = Get-DedupStateDirectory -StateDirectory $StateDirectory -CloudRoots $cloudRoots
    $liveSession = [bool]($Live -and -not $WhatIfPreference)
    $scan = $null
    $scanOptions = @{
        StateDirectory = $StateDirectory
        OutputDir = $OutputDir
        MinSizeMB = $Config.MinSizeMB
        KeepPolicy = $Config.KeepPolicy
        ProtectedPaths = $Config.ProtectedPaths
        ExcludedExtensions = $Config.ExcludedExtensions
        CustomCloudExclusions = $Config.CustomCloudExclusions
        ExportReport = $ExportReport
        ReportFormat = $ReportFormat
        DriveTimeoutSeconds = $DriveTimeoutSeconds
        IncludeEmpty = $IncludeEmpty
    }
    while ($true) {
        try {
            $cloudRoots = @(Get-DedupCloudRoots -CustomCloudExclusions $Config.CustomCloudExclusions)
            Show-DedupConsoleDashboard -CloudRoots $cloudRoots -Live $liveSession
            Write-Information '1 Storage audit | 2 Scan and review | 3 Auto-Pilot | 4 Folder migration' -InformationAction Continue
            Write-Information '5 DriveFS cache | 6 Restore quarantine | l Toggle live mode | q Quit' -InformationAction Continue
            $choice = ([string](Read-Host 'Select an action')).Trim()
            switch ($choice) {
                '1' {
                    $audit = Invoke-StorageAudit -OutputDir $OutputDir -StateDirectory $StateDirectory -Config $Config
                    if ($audit.TextPath) {
                        Show-DedupConsoleResult -Result $audit -Property TextPath, JsonPath
                    } else {
                        $topology = $audit.Snapshot.Topology
                        Write-Information ("Audit preview found {0} logical volumes and {1} physical disks." -f
                            $topology.LogicalVolumes.Count, $topology.PhysicalDisks.Count) -InformationAction Continue
                    }
                }
                '2' {
                    $scope = Read-DedupScope -LocalPaths $LocalPaths -DriveRemote $DriveRemote
                    $cacheToken = if ($liveSession) { Read-Host 'Type EXECUTE to save the scan and hash caches (blank previews)' }
                    $persistScan = [string]::Equals($cacheToken, 'EXECUTE', [StringComparison]::Ordinal)
                    $scan = Invoke-DedupScan @scanOptions @scope -Live:$persistScan -ExecutionToken $cacheToken
                    if ($scan.ReportPath) { Write-Information "Scan report $($scan.ReportPath)" -InformationAction Continue }
                    Show-DedupConsoleResult -Result $scan.Statistics
                    $reviewArgs = @{
                        Scan = $scan
                        Live = $liveSession
                        StateDirectory = $StateDirectory
                        LocalDeleteMode = $Config.LocalDeleteMode
                        ProtectedPaths = $Config.ProtectedPaths
                        CustomCloudExclusions = $Config.CustomCloudExclusions
                    }
                    $scan = Invoke-DedupInteractiveReview @reviewArgs
                }
                '3' {
                    if (-not $scan) {
                        $scope = Read-DedupScope -LocalPaths $LocalPaths -DriveRemote $DriveRemote
                        $scan = Invoke-DedupScan @scanOptions @scope
                        if ($scan.ReportPath) { Write-Information "Scan report $($scan.ReportPath)" -InformationAction Continue }
                        Show-DedupConsoleResult -Result $scan.Statistics
                    }
                    $strategies = 'HardlinkOnly', 'SmartQuarantine', 'SmartTrash', 'QuarantineOnly', 'TrashOnly', 'AuditOnly', 'Compare'
                    Write-Information '1 HardlinkOnly | 2 SmartQuarantine | 3 SmartTrash | 4 QuarantineOnly | 5 TrashOnly | 6 AuditOnly | 7 Compare' -InformationAction Continue
                    $strategy = $strategies[(Get-DedupReviewIndex -Text (Read-Host 'Choose the Auto-Pilot strategy') -Count $strategies.Count)]
                    $allowPeers = $false
                    if ($strategy -in 'SmartQuarantine', 'QuarantineOnly') {
                        $allow = Read-Host 'Type PEERS to include targets with all hardlink paths in scan scope (blank skips such targets)'
                        $allowPeers = [string]::Equals($allow, 'PEERS', [StringComparison]::Ordinal)
                    }
                    $autoArgs = @{
                        Scan = $scan
                        AutoStrategy = $strategy
                        ExcludedExtensions = $Config.ExcludedExtensions
                        ExportReport = [bool](($liveSession -and $strategy -ne 'Compare') -or $ExportReport)
                        OutputDir = $OutputDir
                        StateDirectory = $StateDirectory
                        KeepPolicy = $Config.KeepPolicy
                        LocalDeleteMode = $Config.LocalDeleteMode
                        ProtectedPaths = $Config.ProtectedPaths
                        CustomCloudExclusions = $Config.CustomCloudExclusions
                        AllowPeerRemoval = $allowPeers
                    }
                    $preview = Invoke-DedupAutoPilot @autoArgs
                    if ($strategy -eq 'Compare') {
                        $table = $preview.Comparison | Format-Table Strategy, Actions,
                            @{ Name = 'Hardlinks'; Expression = { Format-DedupIecSize $_.HardlinkBytes } },
                            @{ Name = 'Local removal'; Expression = { Format-DedupIecSize $_.LocalRemovalBytes } },
                            @{ Name = 'Drive Trash'; Expression = { Format-DedupIecSize $_.DriveTrashBytes } } |
                            Out-String -Width 140
                        Write-Information $table -InformationAction Continue
                        Write-Information 'Logical estimates only. Quarantine and Trash retain data. Multi-link removal is disabled.' -InformationAction Continue
                        if ($preview.ComparisonPath) { Write-Information "Comparison $($preview.ComparisonPath)" -InformationAction Continue }
                        continue
                    }
                    if ($preview.PlanPath) {
                        Write-Information "Preflight plan $($preview.PlanPath) contains $($preview.Plan.Count) operations." -InformationAction Continue
                    } else {
                        Write-Information "Preflight preview contains $($preview.Plan.Count) operations." -InformationAction Continue
                        if ($preview.Plan.Count) {
                            $planText = $preview.Plan | Format-Table Action, TargetPath, SurvivorPath, SizeBytes, PeerCount -Wrap | Out-String -Width 180
                            Write-Information $planText -InformationAction Continue
                        }
                    }
                    if ($liveSession -and $preview.Plan.Count) {
                        $token = Read-Host 'Review the CSV. Type EXECUTE to apply the plan'
                        # Bind approval to the rows shown. Replanning could select a different survivor.
                        if (!(Confirm-DedupExecution -Live:$liveSession -ExecutionToken $token -RequiredToken EXECUTE)) { continue }
                        if (!$PSCmdlet.ShouldProcess("$($preview.Plan.Count) reviewed duplicate actions", $strategy)) { continue }
                        $batch = @{
                            Scan = $scan
                            Plan = $preview.Plan
                            Live = $true
                            ExecutionToken = $token
                            PersistScan = $true
                        }
                        foreach ($name in 'StateDirectory','KeepPolicy','LocalDeleteMode','ProtectedPaths',
                                'CustomCloudExclusions','ExcludedExtensions','AllowPeerRemoval') {
                            $batch[$name] = $autoArgs[$name]
                        }
                        $result = Invoke-DedupActionBatch @batch
                        if ($result.ScanSnapshotError) { Write-Warning "Scan snapshot could not be saved. $($result.ScanSnapshotError)" }
                        Write-Information "Completed $($result.Results.Count) operations. Manifest $($result.WalPath)" -InformationAction Continue
                    }
                }
                '4' {
                    $source = ([string](Read-Host 'Source folder')).Trim().Trim('"')
                    $destination = ([string](Read-Host 'Destination folder')).Trim().Trim('"')
                    if (-not $source -or -not $destination) { throw 'Enter both folder paths.' }
                    $migrationArgs = @{
                        SourcePath = $source
                        DestinationPath = $destination
                        StateDirectory = $StateDirectory
                        LocalDeleteMode = $Config.LocalDeleteMode
                        ProtectedPaths = $Config.ProtectedPaths
                        CustomCloudExclusions = $Config.CustomCloudExclusions
                    }
                    Show-DedupConsoleResult -Result (Invoke-SafeFolderMigration @migrationArgs)
                    if ($liveSession) {
                        $token = Read-Host 'Type MIGRATE to copy, verify and quarantine the source'
                        if ([string]::Equals($token, 'MIGRATE', [StringComparison]::Ordinal)) { $scan = $null }
                        Show-DedupConsoleResult -Result (Invoke-SafeFolderMigration @migrationArgs -Live -ExecutionToken $token)
                    }
                }
                '5' {
                    $preview = Invoke-DriveFsCacheTool -StateDirectory $StateDirectory -Config $Config
                    Write-Information "Found $($preview.Caches.Count) DriveFS caches." -InformationAction Continue
                    Show-DedupConsoleResult -Result $preview.Caches
                    foreach ($issue in $preview.Errors) { Write-Warning $issue }
                    if ($liveSession -and $preview.Caches.Count) {
                        Write-Warning 'Confirm Drive for desktop reports all files synced. Offline edits and unsynced uploads can reside in the cache.'
                        $token = Read-Host 'Type PURGE to move the active caches to reversible quarantine'
                        if ([string]::Equals($token, 'PURGE', [StringComparison]::Ordinal)) { $scan = $null }
                        Show-DedupConsoleResult -Result (Invoke-DriveFsCacheTool -StateDirectory $StateDirectory -Config $Config -Live -ExecutionToken $token)
                    }
                }
                '6' {
                    $manifests = @(Restore-DedupQuarantine -StateDirectory $StateDirectory -CustomCloudExclusions $Config.CustomCloudExclusions -List)
                    if (-not $manifests.Count) {
                        Write-Information 'No quarantine manifests found.' -InformationAction Continue
                        continue
                    }
                    for ($index = 0; $index -lt $manifests.Count; $index++) {
                        Write-Information ("  {0}. {1}" -f ($index + 1), $manifests[$index].Name) -InformationAction Continue
                    }
                    $number = Read-Host 'Manifest number (blank returns to the menu)'
                    if (-not $number) { continue }
                    $manifest = $manifests[(Get-DedupReviewIndex -Text $number -Count $manifests.Count)]
                    $restoreArgs = @{
                        ManifestPath = $manifest.FullName
                        StateDirectory = $StateDirectory
                        CustomCloudExclusions = $Config.CustomCloudExclusions
                    }
                    $preview = @(Restore-DedupQuarantine @restoreArgs)
                    Show-DedupConsoleResult -Result $preview
                    $ready = @($preview | Where-Object Status -EQ 'Ready' | ForEach-Object { [guid]$_.OperationId })
                    if ($liveSession -and $ready.Count) {
                        $operations = ([string](Read-Host 'Operation IDs to restore (comma-separated, blank selects all Ready rows shown)')).Trim()
                        $restoreArgs.OperationId = $ready
                        if ($operations) {
                            $restoreArgs.OperationId = @($operations -split '\s*,\s*' | ForEach-Object { [guid]$_ })
                            foreach ($id in $restoreArgs.OperationId) {
                                if ($id -notin $ready) { throw 'Choose only Ready operation IDs from this preview.' }
                            }
                        }
                        $token = Read-Host 'Type RESTORE to execute'
                        if ([string]::Equals($token, 'RESTORE', [StringComparison]::Ordinal)) { $scan = $null }
                        Show-DedupConsoleResult -Result (Restore-DedupQuarantine @restoreArgs -Live -ExecutionToken $token)
                    }
                }
                'l' {
                    if ($liveSession) {
                        $liveSession = $false
                    } elseif (-not $WhatIfPreference) {
                        $token = Read-Host 'Type LIVE to enable live actions for this launch'
                        $liveSession = [string]::Equals($token, 'LIVE', [StringComparison]::Ordinal)
                    }
                }
                'q' { return }
                '' { return }
                default { Write-Information 'Choose a listed action.' -InformationAction Continue }
            }
        } catch {
            Write-Warning $_.Exception.Message
        }
    }
}
