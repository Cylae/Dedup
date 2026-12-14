# DedupMaster Pro

DedupMaster Pro 3.0 audits Windows storage, finds duplicate local files and Google Drive objects, and helps you reclaim space with verified NTFS hardlinks or reversible removal. It starts in dry-run mode. A live operation requires both an explicit opt-in and an operation-specific confirmation token.

## Requirements

- Windows 10 or 11 and [PowerShell 7.4 or later](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-windows).
- NTFS for hardlink replacement. Scans, quarantine, and migration also support eligible local volumes where the required filesystem operations are available.
- [rclone 1.75 or later](https://rclone.org/downloads/) on `PATH` for hybrid or Drive-only scans. Configure a named Google Drive backend with `rclone config`.
- `robocopy.exe`, included with Windows, for folder migration. [smartmontools](https://www.smartmontools.org/) is optional for deeper hardware telemetry.

## Start here

Open PowerShell in the repository. These commands start the interactive console, audit storage, and preview a local scan and a quarantine plan.

```powershell
$local = Join-Path $env:USERPROFILE 'Downloads'
$reports = Join-Path $env:LOCALAPPDATA 'DedupMaster-Reports'

.\DedupMaster.ps1
.\DedupMaster.ps1 -Mode Audit -OutputDir $reports
.\DedupMaster.ps1 -Mode Scan -LocalPaths $local -ExportReport -OutputDir $reports
.\DedupMaster.ps1 -AutoMode -AutoStrategy QuarantineOnly -LocalPaths $local -OutputDir $reports
```

Use a local `-OutputDir` if your Desktop is cloud-backed. To approve the exact AutoPilot rows you reviewed, use option `3` in a live menu session. A separate CLI invocation builds a fresh plan. See [AutoPilot](docs/commands.md#autopilot) for the differences.

## Documentation

- [Commands and configuration](docs/commands.md) covers the menu, module API, CLI options, and runnable examples.
- [Storage operations and recovery](docs/operations.md) covers audit outputs, hardlinks, migration, DriveFS caches, and restoration.
- [Architecture decisions](docs/architecture.md) explains how a duplicate becomes an approved action, what can fail, and where to extend the code.
- [Development and verification](docs/development.md) covers the source layout, scan stages, state files, tests, and portable build.

## Build and verify

```powershell
Install-PSResource -Name Pester -Version 5.9.2 -Scope CurrentUser
Install-PSResource -Name PSScriptAnalyzer -Version 1.25.0 -Scope CurrentUser
.\scripts\Build-SingleFile.ps1
.\scripts\Test-Repository.ps1
```

The bundle is written to `dist\DedupMasterPro.ps1`. Run it with the same arguments as `DedupMaster.ps1`.
