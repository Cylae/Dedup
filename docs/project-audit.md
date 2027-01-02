# Project audit and roadmap

27 December 2026 · Baseline `b863226` (4.2.0) · Follow-up 4.2.1

## Decision for operators

Use `keep-drive` for reversible local staging. Use `free-local` only after
checking independent backups and account access. The initial scan uses
inventory metadata. Run `apply PLAN` to validate the actual proposed batch.
With an exported selection, include `--selection FILE` during both validation
and execution. A successful check is specific to that point in time.

## Findings reproduced and fixed

The first four scenarios below were run on temporary files against 4.2.0
and failed their expected safety checks. Regression cases are in
[operations](../tests/test_operations.py) and [Drive scope](../tests/test_scope.py).

| Priority | Observed behavior in 4.2.0 | Change and test in 4.2.1 |
| --- | --- | --- |
| High | Two permanent local removals were planned. The second Drive owner check failed after the first local file was gone. | Check every distinct Drive survivor in the selected deletion batch before opening the journal. Both originals remain when the second check fails. Verify ownership again after hashing each target. |
| High | A regular file occupied the second quarantine directory. The first target moved before the obstruction was found. | Check each distinct staging parent during validation. An obstructed batch leaves all targets in place and creates no operation journal. |
| High | Directory migration copied and staged a file with a saved excluded extension. | Refuse the entire migration during inspection. Repeat the extension check during copying. |
| High | Recovery marked a migrated tree ready after a descendant was explicitly excluded. | Recheck directory policy against current exclusions and protections. The staged tree stays available. |
| Medium | An alternate restore path could have an excluded extension. | Check the destination suffix and retain the staged file on refusal. |
| Maintenance | The documented mypy check reported two missing annotations in the directional planner. CI omitted static checks and package installation. | Type the two entry lists and add lint, format, type and installed-resource checks to the Python 3.13 job. |

## Review scope and remaining limits

| Area | Evidence and limitations |
| --- | --- |
| Inventory and performance | Local size indexing spills to SQLite. Sampling precedes full reads where possible. Drive inventory retains path and ID counts plus candidate entries in memory. Highly repetitive sizes and very large reports remain important memory workloads. |
| Matching and planning | Directional strategies require SHA-256. Legacy strategies can still use MD5-only evidence. Rebuilding the reviewed plan and binding selections to its fingerprint limits stale actions. A fingerprint does not authenticate whoever supplied the plan. |
| Drive and DriveFS | Offline rclone fixtures cover changed metadata, ambiguous paths, ownership and interruption. A local rclone backend tests process integration. Real account ownership, shared drives, quota accounting, sync and remote restoration remain unverified. A name can change between the last listing and the Trash request. |
| Local changes and recovery | Windows leases, peer checks, journal intents and restore tests cover file changes and interrupted operations. Permission changes, disconnection, disk exhaustion and concurrent writers can still interrupt a batch. Migration can leave a partial destination. |
| CLI, picker and HTML | Tests exercise command parsing, selection, confirmation and the embedded script. The launcher confirms the full plan. Browser filters affect execution only through an explicitly exported selection. Logs, reports and journals contain private paths. |
| Diagnostics and hardware | Storage audit and DriveFS checks use simulated responses in tests. No physical disk health conclusion or live cache purge is part of this review. |
| Packaging and repository | Review covered the 25 runtime modules, offline HTML, launcher, tests, scripts, documentation, package metadata and Windows workflow. The tracked historical outputs in `.autonomy` and `TestResults` are separate from current results. Preserve history pending a retention decision. |

## Verification

The baseline ran 241 tests on Windows with Python 3.12. Coverage.py reported
89% combined statement and branch coverage of the Python package. This
measurement excludes browser code and child processes.

After the fixes, 247 tests passed locally on each of Python 3.12, 3.13,
3.14 and 3.15. Combined coverage under 3.12 remained 89%. The lowest
figures were terminal input and output (56%), filesystem primitives (71%)
and the Windows adapter (80%). Some branches target platforms other than
Windows. Execution reached 85% and recovery 88%. Prioritize fault tests
over a single coverage target.

Ruff lint and formatting and mypy passed locally. The wheel built without
dependencies, installed into an isolated target and included the HTML
resource. The archive and example ran locally. No hosted CI result is
assumed. See the
[development guide](development.md) for reproduction commands.

## Follow-up on 2 January 2027

The [strict Drive option](drive.md#require-sha-256) now covers both legacy
strategies and separately approved selections. Offline CLI tests exercise
both types of approval and reject a selected MD5-only action before a journal
opens. [Session inspection](recovery.md#inspect-an-interrupted-batch) flags
uncertain outcomes and reports directory access failures.

The [offline review benchmark](validation.md#offline-drive-review-at-scale)
checks each saved decision through export. The Windows browser script now
exercises compressed reports, keyboard navigation, selection downloads,
recovery and [phone reports](phone.md) with folder breakdowns, backup coverage
and location filters on disposable data.

Phone Link and Bluetooth transfer support now covers `phones --details`
(file counts, bytes, newest timestamps, skipped counts, transfer folder
auto-discovery and Windows host process status), folder/coverage analytics in
the explorer and terminal, `phone-read` scoping for hardlink peer checks and
directory pinning under `CrossDevice`, hiding unavailable `cache`/`strategy`/
`review` entries in `--customize`, and `phone-backup --execute BACKUP` for
verified, idempotent, deduplicated incremental copies journaled as `backup`
(non-recovery) entries.

All 283 unit and integration tests passed with `-B -W error` on each of Python
3.12, 3.13, 3.14 and 3.15. Ruff lint and format checks (65 files) and mypy
`--check-untyped-defs` (26 source files) passed cleanly. The example script,
reproducible `dist/dedup.pyz` build, isolated `phones --details` check and
headless Edge Playwright suite (`390px` and `1280px` viewports) passed.

The installed rclone 1.76.1 help and [Drive backend commands](https://rclone.org/drive/#backend-commands)
offer copy and move by ID. Neither provides an ID-bound Trash operation.
Issuing a move before [deletefile](https://rclone.org/commands/rclone_deletefile/)
would introduce an extra remote change and still require a path for the
last request. Dedup retains the path-based operation and its documented
race window. No live Drive account or physical disconnect was tested.

## Original development priorities

| Order | Work | Acceptance criterion |
| --- | --- | --- |
| 1 | Exercise ownership and Trash on an isolated Drive test profile with disposable fixtures and explicit authorization. | Test owned, shared, renamed and duplicate-name objects. Record remote IDs before and after the operation and restore test objects. No unrelated object changes. |
| 2 | Reduce exposure to path changes and weak evidence. | Evaluate an ID-bound remote operation and a SHA-256-only execution policy across legacy strategies. A replaced object or MD5-only pair cannot authorize a destructive action under the strict policy. |
| 3 | Measure peak memory through inventory, planning and report export together. | Compare unique-size and same-size workloads at 100k and 1M items. Report peak process memory, time and equivalence of actions for each stage. |
| 4 | Improve recovery after interrupted batches. | Show completed, uncertain and recoverable operations separately. Never replay a remote Trash request automatically. |
| 5 | Extend real browser and platform checks. | Cover compressed reports, selection download, keyboard navigation and narrow displays in CI. Test removable-volume loss on disposable hardware. |
