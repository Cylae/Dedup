# Commands and configuration

Run `DedupMaster.ps1` from PowerShell 7.4 or later on Windows. The launcher restores the caller's console encoding on exit. To use the commands directly, import the module from the repository root.

```powershell
Import-Module .\DedupMasterPro.psd1
Get-Command -Module DedupMasterPro
Get-Help Invoke-DedupAutoPilot -Full
```

## Modes and confirmation

| CLI mode | Module command | Purpose | Live token |
|---|---|---|---|
| `Menu` | `Invoke-DedupMaster` | Interactive dashboard and reviewer | Varies by operation |
| `Audit` | `Invoke-StorageAudit` | Export text and JSON storage reports | |
| `Scan` | `Invoke-DedupScan` | Find duplicate groups and optionally export them | `EXECUTE` to save scan state |
| `Auto` or `-AutoMode` | `Invoke-DedupAutoPilot` | Compare strategies or preview and apply one strategy | `EXECUTE` for execution. Compare rejects live mode. |
| `Restore` | `Restore-DedupQuarantine` | List manifests, preview recovery, or restore entries | `RESTORE` |
| `Migrate` | `Invoke-SafeFolderMigration` | Preview a folder move or copy, verify, and quarantine the source | `MIGRATE` |
| `DriveFS` | `Invoke-DriveFsCacheTool` | Inspect account caches or move them to quarantine | `PURGE` |
| `Configure` | `Invoke-DedupMaster -Mode Configure` | Preview or save settings | `EXECUTE` |

Headless live operations require `-Live -ExecutionToken <TOKEN>`. The menu starts in dry-run mode unless you launch it with `-Live`. Select `l` and type `LIVE` to enable it for that session. Each subsequent batch still requires its own token. In the menu, `-WhatIf` disables live actions and displays previews in the console.

### What gets written?

| Invocation | Plan CSV | Scan report | Operational state |
| --- | --- | --- | --- |
| AutoPilot preview without output options | No | No | No |
| AutoPilot preview with `-OutputDir` | Yes | No | No |
| AutoPilot preview with `-ExportReport` | Yes | Yes, when scanning new roots | No |
| Compare with `-OutputDir` or `-ExportReport` | Comparison CSV only | With `-ExportReport` on a new scan | No |
| AutoPilot with `-WhatIf` | No | No | No |
| Authorized AutoPilot run | Yes | Only if requested for a new scan | Journal for attempted changes, snapshot after a successful batch with results |

Set `-OutputDir` to a local folder if your Desktop is cloud-backed. Reports can include full paths and object IDs. Review them before sharing.

## Scan local and Drive files

```powershell
$reports = Join-Path $env:LOCALAPPDATA 'DedupMaster-Reports'
$scan = .\DedupMaster.ps1 -Mode Scan -LocalPaths 'D:\Media','E:\Backup' `
    -DriveRemote 'gdrive:Media' -MinSizeMB 1 -KeepPolicy LocalFirst `
    -ExcludedExtensions '.tmp','.part' -ExportReport -OutputDir $reports
$scan.Statistics
$scan.Groups | Select-Object Id,Kind,SizeBytes,RecoverableBytes
```

Supply a named direct Google Drive backend for `-DriveRemote`. A Drive-only scan can omit `-LocalPaths`. A scan with neither scope option uses eligible fixed local volumes. To limit a scan to explicit roots, pass them as an array from an existing PowerShell session. A supplied blank remote stops the scan. When building a parameter dictionary, omit unused keys.

| Option | Effect |
|---|---|
| `-MinSizeMB` | Minimum byte size expressed in MiB. The default is 1 MiB. |
| `-IncludeEmpty` | Permit zero-byte entries when the minimum size also permits them. |
| `-KeepPolicy` | Choose `Newest`, `Oldest`, `LocalFirst`, `DriveFirst`, or `ShortestPath`. |
| `-ProtectedPaths` | Give specified path trees priority and exclude them from automatic removal. Local protection follows all NTFS peer names. |
| `-ExcludedExtensions` | Skip the final filename extension. Values are case-insensitive and accept an optional leading dot. |
| `-CustomCloudExclusions` | Exclude additional local roots from storage traversal. |
| `-ExportReport -OutputDir` | Save the scan result. The default directory is the Desktop. |
| `-ReportFormat Json\|Csv\|Html` | Choose JSON (default), CSV with one row per duplicate entry, or the [offline explorer](explorer.md). Use with `-ExportReport`. |
| `-StateDirectory` | Use a separate local directory for settings, caches, and manifests. |

Dry-run scans can read existing hashes. An authorized live scan saves the hash cache and scan snapshot after the scan completes. Use `-DriveTimeoutSeconds` to limit the recursive Google Drive listing in Scan or AutoPilot. The default is 3,600 seconds. Direct calls to `Invoke-DedupScan` also accept a .NET `CancellationToken`.

The scan returns the generated file path in `ReportPath`. CSV includes each entry's group, source, path, byte size, last modification time, link count, survivor flag, and protection flag. A CSV for an empty scan contains the column headers. A path that starts like a spreadsheet formula is prefixed with an apostrophe in CSV. JSON keeps the exact paths.

## AutoPilot

For repeatable **previews** from the same inventory, pass an in-memory scan to the module. An empty `-Scan` value stops the command. To change the roots, run a new scan. You cannot combine `-Scan` with `-LocalPaths` or `-DriveRemote`.

```powershell
Import-Module .\DedupMasterPro.psd1
$scan = Invoke-DedupScan -LocalPaths 'D:\Media'
$review = Invoke-DedupAutoPilot -Scan $scan -AutoStrategy Compare -WhatIf
$review.Comparison | Format-Table -AutoSize
```

For a fresh CLI plan and CSV, specify a report directory.

```powershell
$reports = Join-Path $env:LOCALAPPDATA 'DedupMaster-Reports'
$plan = .\DedupMaster.ps1 -AutoMode -AutoStrategy QuarantineOnly `
    -LocalPaths 'D:\Media' -OutputDir $reports
$plan.PlanPath
$plan.Plan | Format-Table Action,TargetPath,SurvivorPath,PeerCount

# After reviewing the scope and the plan
$batch = .\DedupMaster.ps1 -AutoMode -AutoStrategy QuarantineOnly `
    -LocalPaths 'D:\Media' -OutputDir $reports -Live -ExecutionToken EXECUTE
$batch.WalPath
```

**Separate CLI runs build separate plans.** New files, policy changes or different timestamps can change the targets between runs. The module command accepts `-Scan $scan` to reuse an in-memory scan. Current saved and per-call extension exclusions apply to both targets and survivors. If any known hardlink name has an excluded extension, the inode is ineligible, even when that name lies outside the scan roots.

**To approve the displayed rows**, enable live mode in the menu and choose option `3`. Review the generated CSV before typing `EXECUTE`. The menu keeps those rows in memory. Editing the CSV has no effect. If a target becomes protected before execution, the batch stops. Review the policy and start a fresh scan before retrying.

The batch checks the complete plan for conflicts before the first operation. Live verification then checks each pair immediately before acting. A later lock or content change can leave earlier operations committed. Use the journal named in the error to [inspect recovery options](operations.md). `-LocalDeleteMode RecycleBin` requests Shell recycling for eligible local targets. The default is `Quarantine`.

Use `-IncludeEmpty -MinSizeMB 0` to include zero-byte files when AutoPilot runs its own scan. Use `-ExportReport -ReportFormat Csv` to export that scan as CSV. The result gives the scan report as `ScanReportPath` and the separate preflight CSV as `PlanPath`.

| Strategy | Plan |
|---|---|
| `HardlinkOnly` | Hardlink eligible local duplicates to an eligible survivor on each NTFS volume. |
| `SmartQuarantine` | Prefer eligible hardlinks and send remaining eligible local targets to the configured reversible backend. |
| `SmartTrash` | Prefer eligible local hardlinks and send eligible Drive targets to Trash. |
| `QuarantineOnly` | Send eligible local targets to the configured reversible backend. |
| `TrashOnly` | Send eligible Drive targets to Trash. |
| `AuditOnly` | Produce a scan and an empty action plan. This is the default strategy. |
| `Compare` | Return five independent previews in `Comparison`. A requested summary CSV goes to `ComparisonPath`. The action plan stays empty. |

Use `-AllowPeerRemoval` only when you want to move every confirmed in-scope name for a selected hardlinked inode. A peer graph with excluded or undiscovered names blocks that operation. AutoPilot reports logical bytes and identifies actions eligible to release an inode. Quarantine and Trash retain data.

## Interactive reviewer

Select menu item `2`, then filter all active groups, local-only groups, mixed groups, or Drive-only groups. Review the numbered copies, the `[AUTO-KEEP]` candidate, protection markers, and NTFS peer counts.

| Input | Result |
|---|---|
| `N` or `k N` | Keep copy N and plan removal of the other eligible copies. |
| `h N` | Keep copy N and plan eligible same-volume hardlinks. |
| `d N,M` | Plan removal of selected copies while retaining a verified survivor. |
| `o N` | Select a safe local copy in Explorer. |
| `p N` | List known NTFS peer paths and scan coverage. |
| `a` | Apply the configured survivor policy to the group. |
| `s` or Enter | Skip the group. |
| `b` | Go to the previous unresolved group. |
| `q` | Return to the menu. |

Live review requires `OVERRIDE` before an explicitly selected protected operation and `PEERS` before moving a complete multi-link target. Both prompts precede the final `EXECUTE` token. AutoPilot leaves protected targets out of automated removal.

## Persist settings

Preview settings by omitting the live arguments. Supply empty arrays from PowerShell to clear list settings.

```powershell
.\DedupMaster.ps1 -Mode Configure
.\DedupMaster.ps1 -Mode Configure -KeepPolicy LocalFirst -MinSizeMB 1 `
    -ProtectedPaths 'D:\Originals','gdrive:Originals' `
    -CustomCloudExclusions 'X:\CloudMirror' -ExcludedExtensions '.tmp','.part' `
    -Live -ExecutionToken EXECUTE
.\DedupMaster.ps1 -Mode Configure -ExcludedExtensions @() -Live -ExecutionToken EXECUTE
```

Settings are stored in `%LOCALAPPDATA%\DedupMaster\config.json` unless `-StateDirectory` is supplied. Relative local paths are resolved when the configuration is updated. Live mode belongs to the current launch and is excluded from saved settings.
