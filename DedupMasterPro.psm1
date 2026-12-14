#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandArgumentPassing = 'Standard'

if (!$IsWindows) { throw 'DedupMaster Pro requires Windows and PowerShell 7.4 or newer.' }
if ($null -eq ('DedupMaster.Native.DedupNativeV3' -as [type])) {
    $nativeSources = @('DedupNativeV3.cs', 'DedupRecycleBin.cs') | ForEach-Object { Join-Path $PSScriptRoot "src/Native/$_" }
    Add-Type -Path $nativeSources
}

# Load dependencies before their callers. Architecture.Tests.ps1 checks direct function calls.
$sourceFiles = @(
    'Core/JsonReader.ps1', 'Core/PathSafety.ps1', 'Core/Logging.ps1', 'Core/Config.ps1',
    'Core/WalManifest.ps1', 'Core/Mutation.ps1', 'Core/HashCache.ps1', 'Core/StorageTopology.ps1',
    'Core/ReportWriter.ps1', 'Dedup/HtmlReport.ps1',
    'Dedup/SurvivorPolicy.ps1', 'Cloud/DriveMetadata.ps1', 'Cloud/RcloneClient.ps1', 'Cloud/DriveInventory.ps1',
    'Dedup/LocalInventory.ps1', 'Dedup/HashEngine.ps1', 'Dedup/DedupPipeline.ps1',
    'Actions/ActionPlan.ps1', 'Actions/BatchValidation.ps1', 'Actions/LiveVerifier.ps1',
    'Actions/QuarantineEngine.ps1', 'Actions/HardlinkEngine.ps1', 'Actions/DriveTrashEngine.ps1',
    'Actions/ActionBatch.ps1', 'Actions/AutoPilot.ps1', 'Actions/MigrationEngine.ps1',
    'Audit/Formatting.ps1', 'Audit/SmartTelemetry.ps1', 'Audit/DriveFsTools.ps1', 'Audit/StorageAudit.ps1',
    'Actions/Recovery.ps1', 'UI/InteractiveReviewer.ps1', 'UI/ConsoleUI.ps1', 'Core/EntryPoint.ps1'
)
foreach ($sourceFile in $sourceFiles) {
    . (Join-Path $PSScriptRoot "src/$sourceFile")
}

Export-ModuleMember -Function @(
    'Invoke-DedupMaster', 'Invoke-StorageAudit', 'Invoke-DedupScan', 'Invoke-DedupAutoPilot',
    'Restore-DedupQuarantine', 'Invoke-SafeFolderMigration', 'Invoke-DriveFsCacheTool'
)
