# Storage operations and recovery

DedupMaster keeps inspection, planning, and execution separate. The scan records which copies match. Live execution checks the survivor and target again, then writes a durable intent before changing storage. A failed operation can leave earlier operations committed, so use the batch manifest to reconcile results.

## Storage audit

```powershell
Invoke-StorageAudit -OutputDir (Join-Path $env:LOCALAPPDATA 'DedupMaster-Reports')
```

The audit writes `Storage_Audit_<timestamp>.txt` for operators and `Storage_Audit_<timestamp>.json` for tooling. The JSON includes raw byte counts alongside IEC-formatted values where sizes are reported. With `-WhatIf`, the command returns the collected snapshot without writing either report.

| Section | Contents |
|---|---|
| System | Timestamp, Windows build, elevation, motherboard, CPU, memory, and PowerShell version |
| Topology | Drive and volume mappings, partitions, disk and physical-disk data, alignment, sector sizes, and space usage |
| Reliability | Storage Reliability Counters, elevated WMI prediction data, and optional elevated `smartctl` data |
| Devices | Controllers, disks, USB bridges, hubs, and UASP or BOT indicators where Windows exposes them |
| Volume services | Mount points, BitLocker, storage pools, and NTFS or ReFS TRIM status |
| System overhead | Page, hibernation, and swap files, VSS, and per-account DriveFS cache sizes |
| Root listing | Immediate entries under eligible local fixed volume roots |

Elevation can expose additional BitLocker, VSS, and SMART information. Missing tools, ambiguous physical-disk associations, and unavailable telemetry are reported as such. The audit inspects local storage metadata and writes its reports. It skips file-content access on cloud mounts.

## Duplicate actions

Before removing or linking a duplicate, DedupMaster requires an active survivor with a compatible live checksum. Local identity includes the volume and file index. The verifier blocks reparse points, placeholders, and files with active write access. For Drive objects, it verifies the server checksum, object ID, size, and observed modification time. Matching local files requires SHA-256. A Drive match can use MD5 when SHA-256 is unavailable and the scan has no conflicting evidence.

### Hardlink replacement

Eligible copies must belong to distinct inodes on the same NTFS volume. The target must have one link, and the survivor must have fewer than 1,023. Files with named streams or different owners, groups, or access rules are refused. Replacement makes both names share the survivor's data and attributes. Future edits through either name affect both.

DedupMaster stages the original target under a sibling `.dedup_bak_*` path, creates the link, then verifies its inode before removing the backup. The original data remains staged while the target name is between rename and link creation. A crash can leave a sibling backup. A manifest can recover that backup when it matches the recorded identity and checksum and the original name is vacant. [Microsoft hardlink documentation](https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-createhardlinkw)

### Quarantine and Recycle Bin

Same-volume quarantine renames each target under `<volume>:\_DedupMaster_Quarantine\<session>\<original-relative-path>`. Keeping the directory layout and file inode makes restoration reversible. Quarantine retains data on the volume. Reclaimable-byte figures describe logical data eligible for removal, and physical savings depend on allocation, links, and retention.

With `-LocalDeleteMode RecycleBin`, DedupMaster first stages the verified file in quarantine. Shell recycling proceeds only for eligible staged files. Files above 4 GiB, original or staging paths reaching 255 characters, non-fixed volumes, and multi-link targets fall back to quarantine. The manifest records the reason. If recycling succeeds, Windows Recycle Bin restores the file to its staging path. Run WAL restore afterward to return it to its original path.

### Google Drive Trash

Drive inventory requests object metadata and supported checksums through rclone. Live removal uses `deletefile` with `--drive-use-trash=true`. Restore trashed Drive files through the Google Drive interface while retention still permits it. The local restore command handles local paths. A concurrent remote rename or replacement can occur between the stat and trash requests. rclone also manages its own OAuth token cache.

## Restore a session

Start with the manifest named in the batch result or error. If you used a custom `-StateDirectory`, supply it to every recovery command. Use the same local volume that holds the staged files.

```powershell
Import-Module .\DedupMasterPro.psd1
$sessions = @(Restore-DedupQuarantine -List)
$sessions | Format-Table Name,LastWriteTimeUtc,FullName

# Copy the FullName of the session you want to recover
$manifest = Read-Host 'Manifest path'
$preview = @(Restore-DedupQuarantine -ManifestPath $manifest)
$preview | Format-Table Status,OperationId,SourcePath,QuarantinePath,Reason -Wrap
```

### Choose the next step

| Preview status | Meaning |
|---|---|
| `Ready` | The staged data matches the record and the original path is available. |
| `Collision` | The restore destination is occupied. Resolve the collision or choose an alternate path for a staged local file. |
| `Unavailable` | The staging file is absent. Check whether it was already restored, recycled, or moved manually. |
| `Rejected` | A path, checksum, directory identity, or journal record failed verification. Read the `Reason` field. |

### Restore only the reviewed files

Copy one or more IDs from the `Ready` rows. The example asks for one. The final command moves the verified file back to its original location.

```powershell
$id = [guid](Read-Host 'OperationId from a Ready row')
if ($id -notin @($preview | Where-Object Status -EQ Ready | ForEach-Object { [guid]$_.OperationId })) {
    throw 'Select a Ready row from the preview.'
}
Restore-DedupQuarantine -ManifestPath $manifest -OperationId $id -Live -ExecutionToken RESTORE
```

**Omitting `-OperationId` considers the whole manifest.** An explicitly empty list, a zero GUID, duplicates or IDs missing from the preview stop the command before any restore. In menu option **6**, leaving the selection blank includes only the rows shown as `Ready`. A file marked `Collision` stays out of that selection even if its path later becomes vacant.

Each selected item is verified again. Check every returned status. Recovery uses a no-overwrite rename and records its own actions in a new manifest. Keep the original manifests and staged data together until recovery is complete.

### Keep both versions after a collision

Use `-RestorePath` with a single `-OperationId` to recover a quarantined local file or an interrupted hardlink backup while preserving the occupant at the original path. Choose a vacant path on the same volume outside quarantine. Configuration files, caches, snapshots, the manifest tree and reserved backup names cannot serve as destinations. The preview reports the original path in `SourcePath` and the alternate location in `DestinationPath`.

```powershell
$operation = ($preview | Where-Object Status -EQ Collision | Select-Object -First 1).OperationId
$alternate = 'D:\Recovered\report.pdf'
.\DedupMaster.ps1 -Mode Restore -ManifestPath $manifest -OperationId $operation -RestorePath $alternate
.\DedupMaster.ps1 -Mode Restore -ManifestPath $manifest -OperationId $operation -RestorePath $alternate `
    -Live -ExecutionToken RESTORE
```

## Verified folder migration

```powershell
$source = 'D:\Projects'
$destination = 'E:\Projects'
.\DedupMaster.ps1 -Mode Migrate -Source $source -Destination $destination

# After reviewing the preview and destination
$migration = .\DedupMaster.ps1 -Mode Migrate -Source $source -Destination $destination `
    -Live -ExecutionToken MIGRATE
$migration.WalPath
```

Choose a new destination outside the source tree, with at least the source size plus 100 MiB free. A live run uses Robocopy with junction exclusions, then compares every copied file's SHA-256 and the directory layout. It quarantines the source only after verification. The original tree, including excluded junctions, stays recoverable from the manifest. When an error occurs after the recovery journal has been created, the exception includes its path in the message and in `Exception.Data['DedupWalPath']`. On a copy or verification failure, inspect the destination and preserve the source while reconciling the recorded state. The migration can also run between distinct directories on the same volume.

## Google Drive for desktop cache

```powershell
.\DedupMaster.ps1 -Mode DriveFS
Invoke-DriveFsCacheTool -CacheRoot 'C:\DiagnosticFixtures\DriveFS'
```

Preview displays discovered account caches and their sizes. An explicit `-CacheRoot` is available for diagnostics. Live purge operates on the DriveFS cache discovered from the client configuration.

Before purge, confirm in Drive for desktop that sync has completed. Local edits and pending uploads can reside in the cache. Invoke `-Mode DriveFS -Live -ExecutionToken PURGE` to request graceful shutdown, move each active cache to same-volume quarantine, and relaunch the client when applicable. If graceful shutdown is unavailable, quit Drive from the tray and retry. The purge preserves quarantined bytes and reports zero immediate disk reclamation. If Drive creates a new cache at the original path, the restore preview reports a collision until that path is available. [Google Drive for desktop configuration](https://knowledge.workspace.google.com/admin/drive/advanced-drive-for-desktop-configuration)

## Interpreting failures

- `SAFETY_ABORT` means an authorization, survivor, protection, scope, or eligibility check failed. Review the error and the plan before retrying.
- `SAFETY_ABORT_DRIFT` means live evidence differs from the scan or from earlier verification. Refresh the scan before making a new plan.
- A missing or unsuitable Desktop is handled by choosing a safe local `-OutputDir`.
- If an action reports a journal path along with an error, inspect the journal and preview restore before assuming the batch made no changes.
