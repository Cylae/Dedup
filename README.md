# DedupMaster Pro

[![Windows verification](https://github.com/Cylae/Dedup/actions/workflows/windows-verification.yml/badge.svg?branch=main)](https://github.com/Cylae/Dedup/actions/workflows/windows-verification.yml)
**Windows 10 / 11** · **PowerShell 7.4+** · **Dry run by default**

Find identical files across local disks and Google Drive. Review which copy survives, inspect hardlink peers, and choose between same-volume quarantine, NTFS hardlinks and Drive Trash.

[Try the demo](#three-files-one-decision) · [Explore duplicates](#compare-five-strategies-in-one-scan) · [Recover a file](docs/operations.md#restore-a-session) · [Build from source](#build-and-verify)

## Three files, one decision

Open PowerShell in this checkout and run the [example](examples/Preview-Duplicates.ps1). It creates three 16-byte files under your temporary directory, runs the real planner with `-WhatIf`, then removes the fixtures. It needs no administrator privileges or Drive account.

```powershell
.\examples\Preview-Duplicates.ps1
```

```mermaid
flowchart LR
    A["original.txt<br/>invoice: paid 01"] --> D["Matching SHA-256"]
    B["copy.txt<br/>invoice: paid 01"] --> D
    C["edited.txt<br/>invoice: paid 02"] --> E["Different contents<br/>Leave alone"]
    D --> F["Keep original.txt<br/>Protected"]
    D --> G["Preview quarantine<br/>copy.txt"]
    classDef keep fill:#d1fae5,stroke:#059669,color:#064e3b
    classDef plan fill:#fef3c7,stroke:#d97706,color:#78350f
    classDef skip fill:#e0e7ff,stroke:#6366f1,color:#312e81
    class F keep
    class G plan
    class E skip
```

| DryRun | Action | Target | Survivor | Bytes |
| --- | --- | --- | --- | ---: |
| True | QuarantineLocal | copy.txt | original.txt | 16 |

All three files have the same size. Only two match byte for byte. Protecting the original determines which of those two stays. **The preview moves nothing.** Even live quarantine keeps the bytes on the same volume so they can be restored.

## Compare five strategies in one scan

New in **3.1**. See how many copies each strategy would touch, then open a searchable report in your browser. This example reads your Downloads folder and writes two reports. It leaves the scanned files and saved scan state alone.

```powershell
$review = .\DedupMaster.ps1 -AutoMode -AutoStrategy Compare `
    -LocalPaths (Join-Path $env:USERPROFILE 'Downloads') `
    -ExportReport -ReportFormat Html `
    -OutputDir (Join-Path $env:LOCALAPPDATA 'DedupMaster-Reports')
$review.Comparison | Format-Table -AutoSize
$review.ComparisonPath
Invoke-Item -LiteralPath $review.ScanReportPath
```

In **Duplicate explorer**, open a group and choose **Add to shortlist**. Set **Show** to **Shortlist**, then select **Export matches as CSV** before closing the tab. [Learn how to read the estimates and review hardlinks](docs/explorer.md).

## Scan a folder

```powershell
$folder = Join-Path $env:USERPROFILE 'Downloads'
$scan = .\DedupMaster.ps1 -Mode Scan -LocalPaths $folder
$scan.Statistics
$scan.Groups | Select-Object -First 10 Kind, SizeBytes, RecoverableBytes,
    @{ Name = 'Keep'; Expression = { $_.Survivor.FullPath } }
```

The default minimum is 1 MiB. Add `-MinSizeMB 0` for smaller files. Always pass a folder for a targeted scan. Omitting both local paths and the Drive remote scans eligible fixed local volumes.

| I want to… | Start here |
| --- | --- |
| Review duplicate groups one at a time | Run `.\DedupMaster.ps1` and choose **2**. [Reviewer keys](docs/commands.md#interactive-reviewer) |
| Approve a specific set of actions | Choose **3** in a live menu session. Review the CSV before typing the token. [AutoPilot](docs/commands.md#autopilot) |
| Understand the risks of shared data | [Hardlink replacement](docs/operations.md#hardlink-replacement) |
| Inspect disks, SMART telemetry and cache usage | [Storage audit](docs/operations.md#storage-audit) |
| Move a directory and verify the copy | [Folder migration](docs/operations.md#verified-folder-migration) |
| Investigate a stopped batch | [Recovery guide](docs/operations.md#restore-a-session) |

> [!IMPORTANT]
> Separate CLI runs create separate plans. If a batch stops partway through, earlier operations can remain committed. Keep the journal path from the error and preview recovery before retrying.

## Requirements

- Windows 10 or 11 and [PowerShell 7.4 or later](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-windows).
- NTFS for hardlink replacement. Scans, quarantine, and migration also support eligible local volumes where the required filesystem operations are available.
- [rclone 1.75 or later](https://rclone.org/downloads/) on `PATH` for hybrid or Drive-only scans. Configure a named Google Drive backend with `rclone config`.
- `robocopy.exe`, included with Windows, for folder migration. [smartmontools](https://www.smartmontools.org/) is optional for deeper hardware telemetry.

## Documentation

- [Duplicate explorer and strategy comparison](docs/explorer.md) walks through a read-only review from scan to shortlist.
- [Commands and configuration](docs/commands.md) covers the menu, module API, CLI options, and runnable examples.
- [Storage operations and recovery](docs/operations.md) covers audit outputs, hardlinks, migration, DriveFS caches, and restoration.
- [Architecture decisions](docs/architecture.md) explains how a duplicate becomes an approved action, what can fail, and where to extend the code.
- [Development and verification](docs/development.md) covers the source layout, scan stages, state files, tests, and portable build.

## Build and verify

```powershell
Install-PSResource -Name Pester -Version 5.9.2 -Scope CurrentUser
Install-PSResource -Name PSScriptAnalyzer -Version 1.25.0 -Scope CurrentUser
.\scripts\Build-SingleFile.ps1
.\examples\Preview-Duplicates.ps1 -Portable
.\scripts\Test-Repository.ps1
```

The standalone bundle is written to `dist\DedupMasterPro.ps1`. Run it with the same arguments as `DedupMaster.ps1`.

For release checks, run the [clean-room verification](docs/development.md#verify-a-release-on-windows) from a clean commit. It rebuilds twice and tests the exported Git tree on NTFS.
