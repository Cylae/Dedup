@{
    RootModule = 'DedupMasterPro.psm1'
    ModuleVersion = '3.0.0'
    GUID = '45e58204-7d59-42be-9c2a-aad872af48ad'
    Author = 'DedupMaster Pro'
    Description = 'Windows storage forensics and verified local and Google Drive deduplication.'
    PowerShellVersion = '7.4'
    CompatiblePSEditions = @('Core')
    FunctionsToExport = @(
        'Invoke-DedupMaster', 'Invoke-StorageAudit', 'Invoke-DedupScan', 'Invoke-DedupAutoPilot',
        'Restore-DedupQuarantine', 'Invoke-SafeFolderMigration', 'Invoke-DriveFsCacheTool'
    )
    CmdletsToExport = @()
    VariablesToExport = @()
    AliasesToExport = @()
    PrivateData = @{
        PSData = @{
            Tags = @('Windows', 'NTFS', 'Storage', 'Deduplication', 'GoogleDrive')
        }
    }
}
