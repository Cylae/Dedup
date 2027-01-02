# Windows validation report

## Offline Drive review at scale

On January 2, 2027, the [offline review benchmark](development.md#measure-an-offline-drive-review) ran once per workload on Windows with 64-bit Python 3.12.10. Each process generated synthetic rclone metadata and parsed it through the Drive inventory. The same paths, object IDs and SHA-256 values appeared in both workloads. The `unique` workload used a distinct size per content item. The `same` workload used 4,096 bytes for every record.

| Records | Sizes | Verified actions | Scan (s) | Plan (s) | Export (s) | Peak working set (MiB) |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 100,000 | unique | 2,000 | 1.301 | 0.049 | 0.072 | 80.8 |
| 100,000 | same | 2,000 | 1.421 | 0.053 | 0.071 | 92.1 |
| 1,000,000 | unique | 20,000 | 13.888 | 0.580 | 0.508 | 550.7 |
| 1,000,000 | same | 20,000 | 14.890 | 0.619 | 0.508 | 676.7 |

The scan includes generating the metadata and grouping matches. Planning includes comparing strategies and preparing a `drive-duplicates` preview. Export covers the compact JSON plan, CSV and compressed HTML. Every run reached its highest recorded working set during the scan. The cumulative peak stayed unchanged after planning and export. At one million records, the same-size workload peaked 126 MiB higher.

Each run verified all expected pairs, action counts and logical bytes after timing. The three saved files agreed on every survivor, target, action and size. The two workloads selected identical paths. Only 4% of records appear in the report, so these figures do not predict the peak for a collection consisting mainly of duplicates. These local measurements exclude network transfer, live Drive requests, browser rendering, action execution, validation of exported files and cleanup.

## Earlier Windows checks

The December 21, 2026 verification covered Dedup 4.0 on Windows with NTFS. All 225 tests passed locally on each of Python 3.12.10, 3.13.17 and 3.14.11 with warnings treated as errors. The test data lived under the project directory. Ruff checked formatting and lint rules, and mypy checked all 25 runtime modules.

The portable build tests compare two archive builds byte for byte and check the member list. An isolated run of the guided workflow used temporary files, hidden Tk dialogs and a simulated browser handoff. The preview identified the correct target, quarantine completed after approval and journal recovery restored the copy. A second set of tests rejects changed plans, edited files and incorrect approvals.

The local 10,000-file NTFS benchmark found all ten expected pairs, hashed 20 files, skipped none and reported 41,060 potential bytes. The scanner took 0.077 seconds and peaked at 27.2 MiB in that run. Those figures exclude fixture creation, cleanup and HTML generation. Larger measurements below are from earlier revisions.

## Concurrent inventory and comparison

The following measurements compare the working tree before and after the parallel inventory and directory batching changes. Times are medians of three runs in seconds for each phase on one local volume. Each version used the same files, a minimum size of zero, automatic worker selection, the operating system cache enabled and the digest cache disabled. The serialized scan and five strategy totals matched for each workload.

| Workload | Scan before | Scan after | Comparison before | Comparison after |
| --- | ---: | ---: | ---: | ---: |
| 1,200 files of 64 bytes | 1.773 | 0.732 | 0.906 | 0.365 |
| 1,200 files of 64 to 363 bytes | 2.340 | 0.871 | 0.938 | 0.367 |
| 48 files around 4 MiB | 0.350 | 0.324 | 0.045 | 0.039 |

The files were distributed by index modulo 16 across nested directories. Each body began with the four-byte little-endian index modulo half the file count, followed by zero padding. Each file had one duplicate. Fixture creation, exports and cleanup were outside the timers.

Thread barriers in `tests/test_parallel.py` verify that two simulated volumes and a Drive listing overlap and that two readers run together. These tests use local fixtures. The table gives no estimate of live Google Drive performance or throughput on separate physical devices.

## Terminal validation

An isolated Windows console accepted P, Space, V, H and Q through the native input buffer. Automated tests exercised 20–120 column widths, input loss, redirected streams, a stalled rclone pipe, pausing across a listing deadline and stopping while hashing a large file with a Drive size match. A live local batch received Q immediately after its first journal intent. That action committed, the second target stayed in place and the journal restored the first target.

Controlled clocks verified a six-second remaining estimate across an 80-second pause, a change in throughput over a 12-second window, a late-starting volume and an eight-second stall. These tests check the calculation under known conditions. Future throughput on a real disk or network remains uncertain.

### Earlier inventory checks

The same 101,000-file NTFS inventory returned identical scan objects with progress disabled, grouped by drive and combined. Each run found 101 groups, hashed 202 files and skipped none. These were single runs with a warm filesystem cache. Separate tests simulate two volumes and a narrow terminal, verify phase ETAs with a controlled clock and compare JSON output with and without progress. Tests also cover menu cancellation, cache hits, hardlink peers, interrupted work and recovery IDs. A storage audit now checks all requested report names before starting probes or writing the first file.

## Findings and regression coverage

| Area | Change and verification |
| --- | --- |
| Overlapping roots | Canonicalize drive letters before inserting paths in SQLite. A directory and a file under it specified with different drive casing now produce one indexed file. |
| Scan memory | Stream the local inventory, reuse directory metadata and defer file identity checks until a size can match. Test both sides of the 32,768-name spill threshold, an interrupted scan and a simulated full disk. |
| Group accuracy | Compare all groups against a separate byte-based reference for 521 files. In another 257-file set with identical sampled ends and different centers, only the two fully identical files group together. |
| Concurrency | Exercise automatic scheduling, mixed volumes, unavailable device information and manual overrides. The local NVMe probe chose four workers. Other device classes used simulated properties. |
| Cleanup | With 11 quarantine targets, count 12 content hashes during execution, including one for the locked local survivor. The separate plan rebuild still reads content independently. Competing writes to the survivor fail. |
| Concurrent changes | Reject new hardlinks during hashing or after journal intent. Stop when another process changes a later target. Recheck the migration destination after moving the source and roll back on drift. Recheck DriveFS immediately before a cache move. |
| Recovery | Terminate child processes at journal intent, quarantine rename, commit, hardlink staging, verified replacement, migration and restore. Inspect the resulting files and journal before recovery. |
| Integration | Exercise the Windows launcher with browser opening disabled, the explorer with a Node.js DOM fixture, and rclone 1.76.1 with a local configuration. Verify that the local backend is refused for Google Drive operations. |

## Scan speed comparison

The table shows median scanner times over three runs per version on the same local NVMe files. Each run used a fresh Python process, automatic worker selection, a zero minimum size and no digest cache. The Windows filesystem cache remained enabled. The baseline was [e812a7a](https://github.com/Cylae/Dedup/commit/e812a7a). All serialized scan results matched the baseline, including group membership, order, paths, digests, warnings and counters. No files were skipped.

| Workload | Groups | Baseline | Optimized | Speedup |
| --- | ---: | ---: | ---: | ---: |
| 101,000 sparse files, mostly unique sizes | 101 | 5.712 s | 0.736 s | 7.76× |
| 1,800 files of 64 bytes | 450 | 3.247 s | 0.956 s | 3.40× |
| 420 files of 128 KiB + 64 bytes with identical sampled ends | 105 | 1.193 s | 0.645 s | 1.85× |
| 48 files of 4 MiB | 12 | 0.177 s | 0.133 s | 1.33× |

The first workload uses the scale benchmark generator. The other three use one directory per workload. Files contain a four-byte little-endian index modulo three quarters of the file count, padded with zeros to the indicated size. The sample workload puts the index immediately after the first 64 KiB. Test data creation, serialization and cleanup are outside the timer. These results depend on hardware and file layout.

## Earlier scale measurements at e812a7a

| Indexed files | Wall time | Peak working set | Full hashes | Duplicate groups | Skipped |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 101,000 | 5.777 s | 39.7 MiB | 202 | 101 | 0 |
| 1,001,000 | 55.472 s | 40.6 MiB | 2,002 | 1,001 | 0 |

Each row measures one run in a separate Python process with automatic worker selection and the digest cache disabled. The timer covers the scanner, including index cleanup. Peak working set includes the interpreter. Fixture generation, fixture deletion, report generation and cleanup actions are outside the timer. The Windows filesystem cache was left intact.

The [benchmark](development.md#run-the-scale-benchmark) uses real sparse NTFS files with one duplicate pair per thousand files and otherwise unique sizes. It checks the exact pairs, total potential bytes, indexed count and skipped count. These measurements characterize inventory performance. A collection dominated by equal sizes, long paths, remote objects or large duplicate groups can require substantially more memory, disk space and hashing time.

## Limits

The local hardware audit returned disk and partition information. Windows denied access to reliability counters. The suite simulates hardware failures, Drive metadata, Trash requests and DriveFS client state. Live Google Drive operations, physical cross-volume migration, the native folder picker, browser rendering and sudden loss of power remain unverified. A process exit exercises journal recovery while the operating system remains running. Keep independent backups and review each plan before execution.
