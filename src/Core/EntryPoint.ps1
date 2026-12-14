function Invoke-DedupMaster {
    <#
    .SYNOPSIS
    Opens the Windows storage console or invokes a specific DedupMaster mode.
    .DESCRIPTION
    Use Scan, Audit, Auto, Restore, Migrate, DriveFS, or Configure for headless operation.
    Mutation requires -Live and the execution token for the selected mode.
    .EXAMPLE
    Invoke-DedupMaster -Mode Scan -LocalPaths 'D:\Pictures' -MinSizeMB 1
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidateSet('Menu','Scan','Audit','Auto','Restore','Migrate','DriveFS','Configure')][string]$Mode = 'Menu',
        [switch]$AutoMode,
        [ValidateSet('HardlinkOnly','SmartQuarantine','SmartTrash','QuarantineOnly','TrashOnly','AuditOnly','Compare')][string]$AutoStrategy,
        [switch]$Live,
        [string]$ExecutionToken,
        [ValidateRange(0.0, 8796093022207.0)][double]$MinSizeMB,
        [string[]]$LocalPaths,
        [string]$DriveRemote,
        [string[]]$ProtectedPaths,
        [string[]]$ExcludedExtensions,
        [string[]]$CustomCloudExclusions,
        [ValidateSet('Newest','Oldest','LocalFirst','DriveFirst','ShortestPath')][string]$KeepPolicy,
        [ValidateSet('Quarantine','RecycleBin')][string]$LocalDeleteMode,
        [switch]$ExportReport,
        [switch]$IncludeEmpty,
        [switch]$AllowPeerRemoval,
        [string]$OutputDir,
        [string]$StateDirectory,
        [Alias('SourcePath')][string]$Source,
        [Alias('DestinationPath')][string]$Destination,
        [Alias('Manifest')][string]$ManifestPath,
        [Alias('OperationIds')][guid[]]$OperationId,
        [string]$CacheRoot,
        [ValidateNotNullOrEmpty()][string]$RestorePath,
        [ValidateRange(1, 86400)][int]$DriveTimeoutSeconds,
        [ValidateSet('Json','Csv','Html')][string]$ReportFormat
    )

    $previousInputEncoding = [Console]::InputEncoding
    $previousOutputEncoding = [Console]::OutputEncoding
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $OutputEncoding = $utf8
    try {
        [Console]::InputEncoding = $utf8
        [Console]::OutputEncoding = $utf8
        if ($AutoMode) {
            if ($Mode -notin 'Menu','Auto') { throw 'Choose AutoMode or another explicit Mode.' }
            $Mode = 'Auto'
        }
        if ($Mode -eq 'Configure') {
            $config = Get-DedupConfig -StateDirectory $StateDirectory -CustomCloudExclusions $CustomCloudExclusions
            $changes = [ordered]@{}
            foreach ($name in $PSBoundParameters.Keys) {
                if ($config.Contains($name)) {
                    $changes[$name] = $PSBoundParameters[$name]
                } elseif ($name -notin 'Mode','StateDirectory','Live','ExecutionToken','WhatIf','Confirm','Verbose','Debug',
                    'ErrorAction','WarningAction','InformationAction','ProgressAction','ErrorVariable','WarningVariable',
                    'InformationVariable','OutVariable','OutBuffer','PipelineVariable') {
                    throw "Parameter -$name does not apply to mode Configure."
                }
            }
            if ($changes.Contains('ExcludedExtensions')) {
                $changes.ExcludedExtensions = @(ConvertTo-DedupExtension -Extensions $changes.ExcludedExtensions)
            }
            if ($changes.Contains('ProtectedPaths')) {
                $changes.ProtectedPaths = @(foreach ($path in $changes.ProtectedPaths) {
                    if (Test-DedupDrivePath -Path $path) { Normalize-DedupPath $path Drive }
                    else { Normalize-DedupPath $path }
                })
            }
            if ($changes.Contains('CustomCloudExclusions')) {
                $changes.CustomCloudExclusions = @(foreach ($path in $changes.CustomCloudExclusions) { Normalize-DedupPath $path })
            }
            if ((Confirm-DedupExecution -Live:$Live -ExecutionToken $ExecutionToken -RequiredToken EXECUTE) -and
                $PSCmdlet.ShouldProcess((Get-DedupStateDirectory $StateDirectory), 'Save DedupMaster configuration')) {
                return [pscustomobject](Save-DedupConfig -Changes $changes -StateDirectory $StateDirectory)
            }
            foreach ($name in $changes.Keys) { $config[$name] = $changes[$name] }
            return [pscustomobject]$config
        }

        $command = switch ($Mode) {
            'Menu' { 'Invoke-DedupConsoleMenu' }
            'Scan' { 'Invoke-DedupScan' }
            'Audit' { 'Invoke-StorageAudit' }
            'Auto' { 'Invoke-DedupAutoPilot' }
            'Restore' { 'Restore-DedupQuarantine' }
            'Migrate' { 'Invoke-SafeFolderMigration' }
            'DriveFS' { 'Invoke-DriveFsCacheTool' }
        }
        $supported = (Get-Command -Name $command -CommandType Function).Parameters
        $arguments = @{}
        foreach ($name in $PSBoundParameters.Keys) {
            if ($name -in 'Mode','AutoMode') { continue }
            # The menu reads the WhatIf preference set by this entry point.
            if ($Mode -eq 'Menu' -and $name -eq 'WhatIf') { continue }
            if ($supported.ContainsKey($name)) {
                $arguments[$name] = $PSBoundParameters[$name]
                continue
            }
            $key = $supported.Keys | Where-Object { $supported[$_].Aliases -contains $name } | Select-Object -First 1
            if ($key) {
                $arguments[$key] = $PSBoundParameters[$name]
            } elseif ($name -notin 'Verbose','Debug','ErrorAction','WarningAction','InformationAction','ProgressAction',
                'ErrorVariable','WarningVariable','InformationVariable','OutVariable','OutBuffer','PipelineVariable') {
                throw "Parameter -$name does not apply to mode $Mode."
            }
        }
        & $command @arguments
    } finally {
        [Console]::InputEncoding = $previousInputEncoding
        [Console]::OutputEncoding = $previousOutputEncoding
    }
}
