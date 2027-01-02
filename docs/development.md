# Development and verification

Use Python 3.12 or later and run from the project root. Local file operations are tested on Windows with NTFS. Some primitives also work on Linux with `renameat2` and advisory locks. Linux cannot discover arbitrary external hardlink names and skips incomplete sets.

## Repository map

| Area | Responsibility |
| --- | --- |
| `__main__.py`, `picker.py`, `One-Click.cmd` | Arguments, execution gates, scope selection, strategy comparison and plan confirmation |
| `options.py`, `filetypes.py`, `progress.py`, `terminal.py` | Interactive settings, extension map, size parsing, keyboard controls, responsive output and phase estimates |
| `model.py`, `scan.py`, `plan.py` | Evidence, candidate filtering, digest grouping, strategies, interactive choices and plan reconstruction |
| `catalog.py`, `media.py` | Temporary SQLite index and Windows storage detection |
| `storage.py`, `filesystem.py`, `win32.py` | Policy validation, strict JSON, file publication, safe paths, handles and locks |
| `execute.py`, `journal.py`, `restore.py` | Live pair checks, hardlinks, quarantine, durable records and recovery |
| `trees.py`, `drivefs.py`, `audit.py` | Verified folder copies, account cache discovery and storage telemetry |
| `drive.py` | rclone metadata and verified Drive Trash operations |
| `phone.py` | Phone Link and transfer folder discovery, Windows host status, folder/coverage summaries and verified incremental backup |
| `reports.py`, `explorer.py`, `explorer.html` | CSV, JSON, terminal summaries and the self-contained HTML interface |

Python filenames in the table are relative to `dedup/`. Tests are in `tests/`.

## Run the checks

```powershell
python -B -W error -m unittest discover -v
python -B examples/preview.py
python -B scripts/build.py
python -B -I dist/dedup.pyz --version
```

The suite uses the standard library. If Node.js is available, a small in-memory DOM fixture runs the explorer's embedded script and checks filtering, pagination, shortlist behavior and CSV output. Without Node that check is skipped. Ruff is optional for local development.

Windows CI runs Python 3.12 through 3.15. The 3.13 job also checks Ruff 0.17.0, mypy 2.4.0 and the installed HTML resource. Run `tests.test_controls` separately to check active-time estimates, console resizing, keyboard shutdown, Drive cancellation and stopping a live batch between actions. Add checkpoints before the next safe unit of work. Avoid pausing or cancelling between a journal intent and the matching file operation.

```powershell
ruff check --no-cache
ruff format --check --no-cache
mypy --cache-dir .work/mypy --check-untyped-defs dedup
```

The build script normalizes line endings and archive metadata, checks the Python sources and includes the offline HTML resource. It publishes only inside the checkout. The build tests compare two archive byte streams, verify the member list and run an isolated copy with a working directory separate from the sources. The generated archive is ignored by Git.

For branch coverage, install Coverage.py in a development environment and run
the following commands from the checkout. The report covers the Python
process running the suite. Some tests exercise subprocesses or JavaScript.

```powershell
python -B -m coverage run --branch --source=dedup -m unittest discover
python -B -m coverage report
```

## GitHub Actions

[Verify Dedup](../.github/workflows/verify.yml) runs on pushes, pull requests
and manual dispatch. The [browser workflow](../.github/workflows/browser.yml)
is reusable and can also run independently. It uses Edge on Windows with
disposable files, launches the portable bundle outside the source package,
exports a selection, checks the phone transfer report and its location filters,
verifies narrow and wide layouts, quarantines one local test copy and restores
it. Run the same check locally with Edge installed.

```powershell
python -m pip install playwright==1.66.1
python -B scripts/build.py
python -B scripts/check_browser.py
```

After the browser and Windows jobs pass, pushes to main and manual runs of
Verify Dedup upload the launcher, zipapp, wheel and SHA-256 manifest for
30 days. Run the workflow manually to rebuild an expired download. Compare
`Get-FileHash .\dedup.pyz -Algorithm SHA256` with `SHA256SUMS.txt` after
extraction. The manifest checks file integrity within the download. The
workflow has read-only repository permissions and creates no public release.

## Run the scale benchmark

On a writable NTFS checkout, run the following command with several GiB of free space. The script creates up to 1,001,000 sparse files under `.work/`. Allow time for both creation and deletion. Avoid running other scans of the checkout while these files exist.

```powershell
python -B -u scripts/benchmark.py --count 1001000
```

The script launches a fresh Python process for each measurement and checks the result against the generated pairs. Use `--count 10000` for a smaller trial. See the [validation report](validation.md) for measurements and limitations.

### Measure an offline Drive review

On Windows, run the following commands to measure the scan, plan and export stages together. Each command runs two fresh processes in sequence and prints one JSON line per workload. The `unique` workload assigns a different size to each distinct content item. The `same` workload gives every file the same size. Both have one identical pair per 50 records.

```powershell
python -B scripts/benchmark.py --review --count 100000
python -B scripts/benchmark.py --review --count 1000000
```

The script generates synthetic rclone responses in memory. It never starts rclone, contacts an account or executes the plan. It writes only the review files under a temporary directory in `.work/`. Each stage reports elapsed seconds and the process's cumulative peak working set in MiB. After timing, the script verifies the duplicate groups, comparison totals and the exact survivor, target, action and size in the JSON plan, CSV and HTML against the generated pairs. Any mismatch fails the run.

## Test boundaries

Tests create disposable workspaces below `.work/`. Real local operations include NTFS hardlinks, ACL differences, alternate streams, long paths, junction rejection, lock contention, quarantine, interrupted swaps, collision handling, cached edits with restored timestamps and verified directory migration. Fault injections model failed journal writes, conflicting records, failed link creation and corrupted copies. The Windows launcher is exercised with browser opening disabled. The folder picker and browser handoff are mocked.

The Drive fixture runs as a subprocess over pipes. The combined One-click test uses two temporary roots and that fixture to check cross-source grouping, report generation and dry-run plan reconstruction. Where Tk is available, tests operate the scope, strategy and confirmation dialogs in hidden windows. Guided review tests cover cancellation, edits to plans and files, explicit approval, local quarantine and restoration.

An optional integration test runs an installed rclone against a private local backend and verifies that Dedup rejects it for Drive operations. No account is necessary. Hardware and DriveFS client probes in the suite are simulated. Phone tests use temporary profile folders. Live phone synchronization, cloud accounts, physical cross-volume migration, elevated device telemetry and power interruption on real hardware require separate environment-specific validation.

When changing a mutation, add a success test and a failure after the intent has been flushed. Check the original data, surviving identity, reported journal and recoverability. When changing the plan schema or policy, test an old plan, new safeguards and a target that changes between preview and execution.
