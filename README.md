# Dedup

[![Verify Dedup](https://github.com/Cylae/Dedup/actions/workflows/verify.yml/badge.svg?branch=main)](https://github.com/Cylae/Dedup/actions/workflows/verify.yml)

## Download for Windows

Open the [latest successful main builds](https://github.com/Cylae/Dedup/actions/workflows/verify.yml?query=branch%3Amain+is%3Asuccess), choose a run and download **Dedup-Windows** under **Artifacts**. Sign in to GitHub if prompted. Extract the ZIP and keep `One-Click.cmd` next to `dedup.pyz`. Install Python 3.12 or later with Tk on PATH, then double-click the launcher. The wheel is optional. [Google Drive setup](docs/drive.md) requires rclone.

Find identical files across local folders and Google Drive. Review a proposed survivor for each group, compare cleanup strategies and recover quarantined files from a journal.

**Windows 10 or 11 · Python 3.12+ · No third-party Python packages required**

## One-click review

For an Android phone, see [Phone Link and Bluetooth transfers](docs/phone.md).
Inspect active views and transfer folders, review storage breakdowns and
backup coverage, or run a verified incremental backup to a local PC folder.
Phone scans never modify or delete files on the device.

Double-click **[One-Click.cmd](One-Click.cmd)** and choose **All local drives + Google Drive** to compare every eligible Windows drive with one [Google Drive profile](docs/drive.md). Check the drive letters and rclone profile, then select **Start scan**. If several profiles are available, select one first.

For a smaller scan choose **One folder + Google Drive** or **Google Drive only**. To [clean Drive](docs/drive.md#choose-where-to-recover-space), preview **Clean Drive**. It sends copies already on disk to Drive Trash and keeps one Drive copy of each remaining duplicate group. To keep Drive instead, preview local quarantine or explicitly select permanent local deletion. **Permanent local deletion has no undo.**

Choose which copy to keep. Directional modes constrain the survivor location. Protected files are never targeted. Dedup compares copies across all selected sources in one run.

Select **Only match Drive files with SHA-256** or add [`--sha256-only`](docs/drive.md#require-sha-256) to omit Drive records that lack SHA-256 from every strategy.

1. After scanning, compare the action counts and sizes in **Review duplicates**. Choose **Report only** or preview a [cleanup strategy](docs/commands.md#choose-a-strategy). Quarantine keeps recoverable local copies. Hardlinks share future edits. Restore Drive Trash through Google Drive.
2. To select individual files, tick the group review box before saving the preview. The terminal lets you pick which copies to keep and which to target.
3. Check **In saved plan** in the offline report and review the exact actions in **Confirm saved plan**. Choose **Keep preview only** to stop here. Filtering the report never changes the plan.
4. To proceed after making a backup, expand the saved preview in the report, copy its full approval hash into the confirmation window and click **Recheck and apply**. Dedup starts a separate verified apply session. Save the recovery journal path.

You can also choose **One folder** or **All local drives** without rclone. Cancel the picker to exit without a scan.

From PowerShell in this checkout, you can also run the command directly.

```powershell
python -m dedup one-click "$HOME\Downloads"
python -m dedup one-click --all-drives --drive 'gdrive:'
```

Replace `gdrive:` with your configured profile. Running `python -m dedup one-click` with no arguments still scans the current directory. Use `--choose` to open the launcher dialog or `--no-open` to skip opening a browser. The picker requires Tk, included in the standard Windows Python installer. With fresh settings, one-click includes every eligible nonempty file. A saved minimum or explicit `--min-size` takes precedence.

Each run creates a separate directory under `.dedup\reviews`. A saved preview contains three files. **Report only** produces `report.html` and `matches.csv` without a plan.

| File | How to use it |
| --- | --- |
| `report.html` | [Explore matches](docs/report.md), filter by location, inspect hardlinks and export a shortlist. |
| `actions.csv` | Review the target, survivor and all affected names for every proposed action. |
| `plan.json` | Keep this with the approval hash shown in the report. Only the separate `apply` command can carry out the plan. |

These files contain private paths. Keep them on a trusted local volume. To process a shortlist separately, choose **Keep preview only**, then [export and review selected groups](docs/report.md#apply-selected-groups).

## Troubleshoot a run

`One-Click.cmd` writes a timestamped debug log under `.dedup\logs`. For a [detailed trace](docs/commands.md#diagnostic-logs) of individual files, run the following command. Traces contain private paths and can grow to several GB on a full disk scan.

```powershell
.\One-Click.cmd --choose --summary --trace
```

If the terminal finishes but the browser does not open, open the saved `report.html` directly. Large reports load in compressed parts and display progress.

## Customize a scan

Open **All file types** in the launcher to select one or more families. For example, select **Videos** and **Plain text and notes**. Choosing **All file types** clears the selection. Filters use the filename extension and ignore case. Files with unknown extensions and files without extensions have separate categories.

```powershell
.\One-Click.cmd --all-drives --type video --summary
python -m dedup one-click D:\Media --type video,image,audio --summary
```

Use the **File type** dropdown in the HTML report to narrow the displayed groups and CSV export. A match on any copy or known hardlink keeps the whole group visible. [All file families and worker settings](docs/commands.md#scan-options)

In automatic mode, local volumes and Google Drive start together. Each volume has its own read limit. Use `--jobs 1` to run inventories in sequence and `--drive-checkers 1` to limit parallel requests within the Drive listing.

Run the first command for a folder picker and an English settings menu. Choose a number to change a setting, press Enter to scan, or enter `q` to cancel. The second command previews two folders with a combined progress bar and prints up to ten groups.

```powershell
.\One-Click.cmd --pick --customize
python -m dedup scan D:\Photos E:\Archive --min-size 512KiB --progress-scope total --limit 10
```

## Keyboard controls

Focus the terminal while progress is running. Press a key without Enter.

| Key | Action |
| --- | --- |
| **P** or **Space** | Pause or resume at a safe checkpoint |
| **Q** | Stop, including while paused. A file operation already in progress can finish first. |
| **V** | Switch between the active drive and combined progress |
| **H** or **?** | Show the shortcuts again |

The progress bar adapts to the terminal width. ETA estimates the **current phase** using recent throughput and excludes paused time. An unknown total or a stall displays `--:--`. Completed changes remain in the journal after a stop. See [terminal controls](docs/commands.md#terminal-controls) for limits and logging options.

## First run without personal files

Run the [sample](examples/preview.py) to create and scan three small files inside this checkout. It protects the original, prints the proposed action and removes its temporary data on exit.

```powershell
python -B examples/preview.py
```

| File | Contents | Decision |
| --- | --- | --- |
| original.txt | invoice 01 | Keep the protected original |
| copy.txt | invoice 01 | Propose quarantine |
| edited.txt | invoice 02 | Leave the different content alone |

## Choose your workflow

| Goal | Command |
| --- | --- |
| Scan without writing reports | `python -m dedup scan .\Photos --min-size 0` |
| Compare strategies | `python -m dedup compare .\Photos .\Backup` |
| Choose survivors interactively | `python -m dedup plan .\Photos --review --save picks.plan.json` |
| Include [Google Drive](docs/drive.md) | `python -m dedup scan .\Photos --drive gdrive:Photos` |
| List [phone views and transfer folders](docs/phone.md) | `python -m dedup phones --details` |
| Back up unbacked phone files | `python -m dedup phone-backup --phone Pixel D:\PhoneBackup` |
| Inspect [recovery journals](docs/recovery.md) | `python -m dedup sessions --details` |
| Inspect [storage capacity](docs/audit.md) | `python -m dedup audit .` |
| Preview a [verified migration](docs/recovery.md#move-a-directory) | `python -m dedup migrate D:\Photos E:\Photos` |
| Inspect Drive for desktop caches | `python -m dedup drivefs` |
| Check all options | `python -m dedup --help` |

Regular scans and plans default to **1 MiB** and require a scope. Size is in bytes. Use `--min-size 0` for small files and add `--include-empty` for empty ones.

## Apply a reviewed plan

Make a backup before consolidating files. In the following example, replace the path with the plan you reviewed. Keep using the same working directory or pass the same `--state` directory to every command.

```powershell
$plan = Read-Host 'Path to the reviewed plan.json'
python -m dedup apply $plan
```

Read each action and compare the approval hash to the one saved at creation. To proceed, enter the original hash when prompted by PowerShell.

```powershell
$approval = Read-Host 'Approval hash from the reviewed plan'
python -m dedup apply $plan --execute $approval
```

Dedup rebuilds the plan from a fresh scan, checks it against the reviewed actions and verifies each pair again before acting. A changed target, survivor or applicable protection can stop the run. The hash identifies the plan contents. Anyone who can replace both a plan and its hash can present a different plan, so use only your own trusted files.

**Keep the journal path.** A batch can stop after some actions succeed. [Preview recovery](docs/recovery.md) before retrying. Quarantine retains the original data on the same volume. Hardlinks share future edits and a completed replacement has no independent backup. Restore Drive Trash through Google Drive.

## Build and verification

```powershell
python -B -W error -m unittest discover -v
python -B scripts/build.py
python -B dist/dedup.pyz --help
```

The portable archive needs a Python interpreter. Node.js enables the optional offline explorer interaction test. No test needs a live Drive account or elevated hardware access.

- [Commands and settings](docs/commands.md) explains scope, policies, approvals, exports and interactive selection.
- [Design and upgrade notes](docs/design.md) covers the rewrite, safety boundaries and changes from DedupMaster Pro 3.1.
- [Development guide](docs/development.md) explains the test suite, portable build and remaining validation limits.
- [Project audit and roadmap](docs/project-audit.md) records the 4.2.1 fixes, verification limits and priorities.
- [Validation report](docs/validation.md) covers the audit, interruption tests and Windows scan benchmarks.

**Upgrading from 3.1** — Keep the old release available for its manifests. Version 4 uses a separate CLI, state directory and journal format. Recreate your protections and exclusions before applying a new plan.
