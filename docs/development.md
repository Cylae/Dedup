# Architecture and verification

## Source layout

| Path | Responsibility |
|---|---|
| `DedupMasterPro.psd1` and `DedupMasterPro.psm1` | Module metadata, native compilation, source loading, and seven public exports |
| `DedupMaster.ps1` | PowerShell launcher and CLI parameter forwarding |
| `src/Native` | Win32 path metadata, inode and peer queries, handle-based moves, hashing, atomic hardlink replacement, and Shell recycling |
| `src/Core` | Path policy, configuration, atomic serialization, cache persistence, WAL, topology, and CLI dispatch |
| `src/Audit` | Storage and SMART reports and DriveFS cache control |
| `src/Cloud` | Bounded rclone processes, Drive metadata streaming, and backend validation |
| `src/Dedup` | Traversal, candidate selection, disk-aware hashing, checksum grouping, and survivor policy |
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
| `Storage_Audit_<timestamp>.txt/.json` and `Dedup_Scan_<timestamp>.json` | Audit and scan exports under the chosen report directory. |

The journal uses UTF-8 without a BOM and one record per line. Schema version 1 records include a timestamp, operation UUID, action and phase, and the paths and evidence relevant to that operation. `INTENT` is flushed to disk before a change. `COMMITTED`, `FAILED`, or `ABORTED` records follow the attempt. A torn final line is ignored during recovery. Use the journal as the authoritative history for changes and recovery. Snapshots and reports are operational views.

## Build and test

From a PowerShell 7.4 or newer session on Windows:

```powershell
Install-PSResource -Name Pester -Version '[5.0.0,6.0.0)' -Scope CurrentUser
Install-PSResource -Name PSScriptAnalyzer -Scope CurrentUser

.\scripts\Build-SingleFile.ps1
.\scripts\Test-Repository.ps1
```

The build inlines the C# and module sources in the launcher and parses the result before writing it. Build outputs live under the ignored `dist\` directory. Two builds from the same source produce the same bytes. To validate a bundle by itself, run:

```powershell
.\dist\DedupMasterPro.ps1 -Mode Configure
Get-FileHash .\dist\DedupMasterPro.ps1 -Algorithm SHA256
```

The verification runner checks PowerShell syntax, source encoding, and PSScriptAnalyzer findings. It then starts Pester 5 in a fresh PowerShell process to isolate installed Pester versions. Use `-StaticOnly` for source checks or `-PesterOnly` for functional tests.

[Windows verification](../.github/workflows/windows-verification.yml) runs those checks in separate PowerShell processes on push and pull request events targeting `main`. It also builds the portable script twice, compares the SHA-256 digests, and runs a configuration preview from the runner's temporary directory. You can start the workflow manually from GitHub Actions.

The tests use isolated NTFS fixtures for hardlink graphs, the link ceiling, locking, long paths, drift, recovery, collision protection, and migration checks. They use an executable rclone fixture for streamed inventory, command failures, and remote drift. The migration suite exercises real Robocopy and injects corruption at the copy boundary. Coverage of physical cross-volume behavior, live Drive accounts, elevated hardware telemetry, and graceful shutdown of a running DriveFS client depends on the host and available services.
