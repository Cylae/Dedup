# Architecture and verification

Read [Architecture decisions](architecture.md) for the approval flow, dependency rules and failure boundaries.

## Source layout

| Path | Responsibility |
|---|---|
| `DedupMasterPro.psd1` and `DedupMasterPro.psm1` | Module metadata, native compilation, source loading, and seven public exports |
| `DedupMaster.ps1` | PowerShell launcher and CLI parameter forwarding |
| `src/Native` | Win32 path metadata, inode and peer queries, handle-based moves, hashing, atomic hardlink replacement, and Shell recycling |
| `src/Core` | Path policy, configuration, atomic serialization, cache persistence, WAL, topology, and CLI dispatch |
| `src/Audit` | Storage and SMART reports and DriveFS cache control |
| `src/Cloud` | Bounded rclone processes, Drive metadata streaming, and backend validation |
| `src/Dedup` | Traversal, candidate selection, disk-aware hashing, checksum grouping, survivor policy and scan reports |
| `src/Actions` | Preflight plans, dual-end verification, quarantine, restoration, Trash, and migration |
| `src/UI` | Dashboard and peer-aware interactive reviewer |
| `tests` and `scripts` | Pester suites, an executable rclone fixture, the build script, and the verification runner |

The module compiles the C# sources once per PowerShell process. File operations use long-path-aware Win32 paths. Paths crossing reparse points or configured cloud exclusions are blocked before entering file-content work.

## Scan pipeline

1. Load eligible entries from the local hash cache. Its key includes normalized path, size, last-write time, inode, and NTFS change time. Files without a usable change time are hashed when needed. A scan ignores hash caches created with the earlier schema.
2. Walk local roots iteratively and stream Drive metadata into exact-size buckets. Common system folders, excluded extensions, and unsafe entries are skipped. The rclone transport reads one object at a time. Candidate indexes still grow with the number of indexed files.
3. Group local candidates by inode and collect their peer paths. Protection and scope information are attached to the whole inode.
4. Schedule quick-hash work for local-only collisions. The hash uses a 64 KiB head and tail, or the entire small file. A bucket with a Drive candidate goes directly to full hashing. The scheduler uses one worker for rotational or unknown disks and bounded parallel work for solid-state storage.
5. Compute SHA-256 and MD5 in one sequential full-file pass. Keep local-local matches keyed by SHA-256. Use server SHA-256 for hybrid matching where available and MD5 where eligible. The survivor policy prioritizes protected copies and uses modification time, path length, and path order to break ties.

## State and reports

| File or directory | Purpose |
|---|---|
| `config.json` | Preferences. Partial updates merge under a lock and are saved atomically. |
| `hash_cache.json` | Versioned hash cache with stale-entry pruning and atomic updates. |
| `last_scan_v3.json` | Snapshot from an authorized scan or action batch. Live batch changes are persisted after the preflight and operations. |
| `manifests\manifest_<session>.jsonl` | Append-only operation journal under the state directory. |
| `Dedup_AutoPlan_<strategy>_<timestamp>.csv` | Preflight rows with target and survivor paths, peer counts, and logical byte estimates. |
| `Storage_Audit_<timestamp>.txt/.json` and `Dedup_Scan_<timestamp>.json/.csv/.html` | Audit and scan exports under the chosen report directory. |
| `Dedup_Comparison_<timestamp>.csv` | One row per cleanup strategy. Each row aggregates the planner output for the same scan. |

The journal uses UTF-8 without a BOM and one record per line. Schema version 1 records include a timestamp, operation UUID, action and phase, and the paths and evidence relevant to that operation. `INTENT` is flushed to disk before a change. `COMMITTED`, `FAILED`, or `ABORTED` records follow the attempt. A torn final line is ignored during recovery. Use the journal as the authoritative history for changes and recovery. Snapshots and reports are operational views.

## Build and test

From a PowerShell 7.4 or newer session on Windows:

```powershell
Install-PSResource -Name Pester -Version 5.9.2 -Scope CurrentUser
Install-PSResource -Name PSScriptAnalyzer -Version 1.25.0 -Scope CurrentUser

.\scripts\Build-SingleFile.ps1
.\scripts\Test-Repository.ps1
```

The build identifies the launcher import and module export in the PowerShell syntax trees. It inlines the C# and module sources, parses the resulting script and flushes a temporary file next to the destination before replacing the output. A locked destination leaves the preceding build intact. Two builds from the same source produce the same bytes. Outputs live under the ignored `dist\` directory.

```powershell
.\dist\DedupMasterPro.ps1 -Mode Configure
.\examples\Preview-Duplicates.ps1 -Portable
Get-FileHash .\dist\DedupMasterPro.ps1 -Algorithm SHA256
```

The verification runner checks PowerShell syntax, source encoding, and PSScriptAnalyzer findings. It then starts Pester 5 in a fresh PowerShell process to isolate installed Pester versions. Use `-StaticOnly` for source checks or `-PesterOnly` for functional tests. The documentation suite runs the README example in two fresh processes and checks repository links and section anchors.

### Verify a release on Windows

Run these commands from the repository root on NTFS with the module versions listed above. Choose the command that matches the change you want to check.

| Command | Scope |
| --- | --- |
| `pwsh -NoProfile -File .autonomy/gatekeeper.ps1 -Fast` | Build twice, compare hashes, run static analysis and validate contracts against the working tree. |
| `pwsh -NoProfile -File .autonomy/gatekeeper.ps1 -Fast -Staged` | Run the same checks against the Git index before committing. |
| `pwsh -NoProfile -File .autonomy/gatekeeper.ps1 -CleanRoom` | Export a clean HEAD into a temporary directory, run the fast checks, exercise the portable script on NTFS and run all Pester tests. |

Commit your changes before the clean-room run. The gate rejects an unclean checkout and checks for drift again before reporting success. Read `.autonomy/last_report.json` for step results and timings. Detailed logs under `.autonomy/logs/` may contain local paths. Keep them private. A failed gate can update checkpoint files, so inspect `git status` before retrying.

[Windows verification](../.github/workflows/windows-verification.yml) runs the clean-room check on pushes, pull requests and manual dispatches. On failure it can upload a summary of counters for seven days. Search the verification step for `Pester location` to find source and test line numbers. The gate filters stack frames to repository files and keeps the original exception text in its private logs.

### Add a module file to the portable build

Put the script under `src/` and insert its relative path in the literal `$sourceFiles` array in `DedupMasterPro.psm1`. Use forward slashes and place dependencies before their callers. Each source file should contain only function definitions. The builder reads the array from the PowerShell syntax tree without executing the module. New folders need no separate registration. Keep the launcher import and native loader in sync with the builder.

```powershell
Invoke-Pester -Path ./tests/Architecture.Tests.ps1,./tests/Build.Tests.ps1
```

The architecture tests compare the module list with the source tree, check for duplicate function names and flag direct calls to functions defined in later files. Dynamic calls such as CLI mode dispatch still need functional tests.

The tests use isolated NTFS fixtures for hardlink graphs, the link ceiling, locking, long paths, drift, recovery, collision protection, and migration checks. They use an executable rclone fixture for streamed inventory, command failures, and remote drift. The migration suite exercises real Robocopy and injects corruption at the copy boundary. Coverage of physical cross-volume behavior, live Drive accounts, elevated hardware telemetry, and graceful shutdown of a running DriveFS client depends on the host and available services.

The directory-access test temporarily denies listing on a fixture folder. It runs the checks with a restricted copy of the current Windows identity so elevated test hosts exercise the same denial. It verifies the access error, pins the directory, checks that inaccessible children are rejected, restores the original access rules and verifies listing again. The helper lives under `tests/fixtures` and is excluded from the portable build.
