# Design and upgrade notes

Dedup 4 is a new Python implementation of the duplicate review and storage workflows previously shipped in DedupMaster Pro 3.1. The Windows filesystem remains the primary target. A small standard-library binding to Windows APIs handles file leases, hardlink enumeration, alternate streams, access checks and rename operations.

## What changed

Review of the earlier implementation highlighted three practical risks. Separate CLI calls could plan different targets, an omitted scan scope could select every fixed disk, and recovery depended on finding both the correct manifest and volume-root quarantine. Version 4 addresses those risks with explicit scope for regular scans, a saved plan that can be reconstructed before execution and per-directory quarantine on the original volume.

| Earlier workflow | Version 4 |
| --- | --- |
| PowerShell launcher, module exports and generated script | Python CLI, optional installable console command and deterministic zipapp |
| Menu or interactive AutoPilot | `one-click`, `compare` and `plan --review` |
| Session token for a freshly selected plan | Separate `apply` command with the original plan's content hash |
| Fixed disk discovery when no paths supplied | Choose all attached local drives in One-Click.cmd or use `one-click --all-drives`. The bare CLI command defaults to the current directory. |
| Volume-root quarantine or optional Shell recycling | Same-volume sibling quarantine with a unique ID per moved name. No Shell Recycle Bin backend. |
| Robocopy with junction exclusions | Exclusive new file creation and content verification. Unsafe or unsupported source entries stop migration. |
| Automatic Drive client shutdown and restart | Check for a stopped client before staging or restoring its cache |
| Disk-specific worker selection | Automatic mode probes each volume independently, with up to four readers per volume and eight local workers overall. An explicit worker count limits local work to one through four workers in total. |
| Per-user state and automatic scan snapshots | Dedicated state under the working directory, optional digest cache and explicit reports |

**Keep version 3.1 for existing recovery records.** Its PowerShell API, configuration, cached hashes and journal formats are incompatible with this version. Use the [previous source tree](https://github.com/Cylae/Dedup/tree/cf8cd9d) separately to finish outstanding recoveries. Preserve the old manifests, quarantine and backups. Re-enter protections, excluded roots and extensions using `configure`, then compare a fresh preview before any live run. Default exclusions keep the old quarantine and interrupted hardlink backups out of new scans.

## From names to actions

1. **Constrain input.** Resolve Windows long names before checking policies. Validate existing ancestors and reject network or redirected devices, reparse points, offline files and recall placeholders. Apply saved exclusions together with per-scan additions.
2. **Index local names.** Overlap the Drive listing with independent volume walkers. A bounded queue feeds one SQLite writer. Group overlapping paths by size and canonical name. For candidate sizes, check identity and collect hardlink names. Compare the observed link count with known names. One protected peer protects the whole file. An excluded peer removes it from consideration.
3. **Filter candidates.** Unique sizes require no content reads. For purely local buckets over 128 KiB per file, sample the first and last 64 KiB. Only matching samples advance. Buckets that contain Drive objects bypass sampling because the server supplies full digests.
4. **Group by complete evidence.** Local matches require SHA-256. A Drive entry with only MD5 can join an unambiguous equal-size MD5 group. Conflicting known SHA-256 values prevent a weak match. MD5-only evidence is weaker and marked in the explorer.
5. **Choose survivors.** Rank protection first, then apply the selected preference and deterministic tie-breaks. Drive-specific strategies restrict the eligible locations and require SHA-256 before selecting a survivor. Manual decisions store paths so an index change cannot select a different copy.
6. **Rebuild before execution.** Hash the canonical JSON plan and compare it to the supplied approval. Re-scan without using the cache and reproduce every row. Reject mismatches, repeated targets and survivor conflicts before opening a journal. Only freshly generated action objects reach execution.
7. **Verify and record.** Check live identities, peer names, timestamps and content before acting. On Windows, consecutive actions with the same local survivor share one open handle that denies writes and deletion. Dedup hashes that survivor once during the sequence and rechecks its metadata and names for subsequent actions. Each target gets a separate verification. The movable target handle permits its own verified rename. Read [recovery](recovery.md) for interruption behavior.

## State and limits

| Location under `--state` | Contents |
| --- | --- |
| `settings.json` | Saved defaults. The parser rejects duplicate keys, unknown fields and invalid types. |
| `hashes.json` | Optional cache refreshed with the latest scan's full-hash candidates. Keys include file identity, length, modification time and filesystem change time. |
| `reviews/` | Timestamped one-click report, CSV and approval plan directories. |
| `logs/` | [Diagnostic logs](commands.md#diagnostic-logs) for troubleshooting. Recovery never reads them. |
| `sessions/` | Append-only JSON Lines history, one newly created file per batch. |
| `writer.lock` | Persistent marker held exclusively during a write session. Its presence alone does not mean a writer is active. |

The local SQLite index starts in memory. Above 32,768 input names it moves to a private `.dedup-tmp-*` directory under the state directory or its nearest existing parent. Choose a trusted, writable location with free space. The index can contain paths, metadata and digests. Normal exit and handled failures remove it. A forced stop can leave scratch files behind. Dedup ignores them on later scans and never uses them for recovery.

The scanner checks each admitted directory's direct children for reserved names, excluded paths and suffixes. It groups siblings within windows of 512 candidate names for metadata and 256 entries for reads. For groups of files in the same canonical Windows directory, it can hold the ancestor directories open against rename while checking each file. Each use rechecks the device mapping and directory attributes. Failed handle acquisition falls back to ordinary path checks. Each read still acquires its own file lease and verifies identity, size, timestamp and link count before and after reading.

Each comparison batch covers up to 256 groups. Strategies share the current link metadata for eligible local paths in that batch. Execution obtains fresh metadata for each live pair. Folder migration hashes the bytes during copying, independently reads back the destination and rechecks the source and destination around staging.

Directory tracking, hardlink names, duplicate results, Drive metadata, local matches for Drive sizes and the optional JSON hash cache can still grow with the collection. Large reports embed their data in a single HTML file and can consume considerable browser memory. Live execution always obtains fresh evidence.

The plan hash and journal checks detect inconsistent records. They provide no authentication against an attacker who controls the files and the approval channel. Use a private, trusted state directory. A writer using different state, a separate sync client or an application modifying a directory can race the operation. Directory migration is a series of verified copies and moves, without a volume snapshot. A remote path can change between the final check and the Trash request. Maintain an independent backup.
