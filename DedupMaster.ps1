#Requires -Version 7.4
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

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandArgumentPassing = 'Standard'
Import-Module (Join-Path $PSScriptRoot 'DedupMasterPro.psd1') -ErrorAction Stop
Invoke-DedupMaster @PSBoundParameters
