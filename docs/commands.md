# Commands and settings

Run `python -m dedup COMMAND --help` from the checkout. The portable form is `python dist/dedup.pyz COMMAND`. PowerShell examples assume an existing local folder and unused output names.

## Pick a scope

For a [phone review or verified backup](phone.md), run `python -m dedup phones --details`
to inspect available Android storage views and local transfer folders. Pass
`--phone NAME` or `--phone-import FOLDER` to `scan` or `one-click` for a
read-only review, or use `phone-backup` to copy unbacked phone files into a
local backup directory on your PC. Phone reviews never create a cleanup plan.

```powershell
python -m dedup scan D:\Photos E:\Archive --min-size 0 --protect D:\Photos\Originals
python -m dedup compare D:\Photos --drive 'gdrive:Photos' --report choices.csv
python -m dedup one-click D:\Photos E:\Archive --no-open
python -m dedup one-click --choose --customize
python -m dedup one-click --all-drives --drive 'gdrive:' --progress-scope total
```

The local arguments can be files or directories. A Drive-only command needs just `--drive`. A regular scan, comparison or plan with no scope stops. The `one-click` command defaults to the current directory when no scope is supplied.

Double-clicking `One-Click.cmd` runs `one-click --debug --choose --summary`. Choose a folder or all eligible local drives, with or without a [Google Drive profile](drive.md). You can also scan Drive alone. Cancel to exit before scanning. Use `--pick` for the folder dialog alone. Both dialogs replace explicit paths and `--drive`.

Use `--all-drives` without local paths to discover Windows drive letters automatically. This includes attached fixed and removable disks. Each eligible volume is scanned once. Network drives, virtual cloud mounts, unavailable letters and SUBST aliases are skipped. Saved and per-run exclusions still apply. The report shows the selected roots and warns about skipped letters.

Add `--drive 'gdrive:'` to include the full configured profile, or `--drive 'gdrive:Photos'` for a remote folder. Dedup normally reads Drive metadata while indexing local volumes, then compares all sources together. If no eligible local drive remains or the requested Drive listing fails, the combined run stops without publishing a review. The saved plan records the exact roots, so a later `apply` does not add newly attached disks.

Every command accepts `--json` for machine-readable output and `--state PATH` for a dedicated local directory. The default is `.dedup` in the working directory. Keep this location private, separate from exclusions, and outside trees you intend to move. Users sharing a state directory share the writer lock.

## Diagnostic logs

Every command accepts `--debug`, `--trace` and `--no-log`. The last option wins. The Windows launcher enables `--debug` by default. Direct Python commands leave logging off unless requested.

```powershell
.\One-Click.cmd --choose --summary --trace
python -m dedup scan D:\Photos --min-size 0 --debug --json > result.json
```

Dedup prints the log path on stderr and creates one UTF-8 file per run in `STATE\logs`. Logging starts after initial state and authorization checks. Even a preview or a cancelled picker can create a log. To watch the newest log from a second PowerShell window in this checkout, run

```powershell
$log = Get-ChildItem .dedup\logs\*.log | Sort-Object LastWriteTime -Descending | Select-Object -First 1
Get-Content -LiteralPath $log.FullName -Encoding utf8 -Tail 30 -Wait
```

- `--debug` records UTC timestamps, scan settings, progress, skipped paths, worker batches, slow reads, rclone status, strategy counts, published sizes, browser launch and exceptions. A heartbeat records thread stacks every 15 seconds, including during long waits. Compare consecutive entries to locate a delay.
- `--trace` also records per-file metadata, filters, reads, cache hits and proposed actions. Try a small folder first. Tracing can slow a scan and use several GB.
- `--no-log` disables diagnostic files. Recovery journals remain active for live changes.

Keep logs private. Redact personal paths and remote names before sharing excerpts. Logs stay until you remove them. A log write failure produces a warning and the command continues. For browser-side errors, check the message on the report and the `[Dedup]` entries in the browser's developer console with verbose messages enabled.

## Terminal controls

```powershell
python -m dedup scan --customize
python -m dedup one-click --pick --customize
python -m dedup plan D:\Photos E:\Archive --min-size 2MiB --progress-scope drive --progress-interval 0.5 --limit 20
python -m dedup scan D:\Photos --progress plain --json 2> progress.log > result.json
```

`--customize` opens an English menu for `scan`, `compare`, `plan` and `one-click`. If a regular scan lacks a scope, the menu prompts for a path. One-click keeps its current-directory default. Choose an option number, type the new value, then press Enter at the menu to begin. Enter `q` to cancel before scanning. The menu edits this run only. Saved protections and exclusions stay in effect. See [Save defaults](#save-defaults) to change future runs.

### Live shortcuts

When both the keyboard and progress stream are attached to a terminal, Dedup displays the shortcuts before work begins. Press one key without Enter. Dialogs and line prompts have their own controls.

| Key | Effect |
| --- | --- |
| `P` or Space | Pause or resume. The local readers and Drive inventory share the pause. The clock stops immediately. Workers finish their current block or safe unit of work. |
| `Q` | Request a cooperative stop, including when paused. Stop a blocked rclone inventory and release waiting workers. |
| `V` | Toggle the active drive and combined counters for the current progress session. Counts survive the switch. |
| `H` or `?` | Show the key guide again. |

An in-flight OS call, report export or journaled action may need to finish before a request takes effect. Stopping does not undo completed actions. If the batch has started, keep the journal path and [check recovery](recovery.md). A stopped migration can leave a partially populated destination. Inspect it before retrying. Use `Ctrl+C` for an interrupt if needed.

Dedup reads no shortcuts with `--no-keys`, `--json`, plain or disabled progress, or redirected input or stderr. The adaptive display shortens the bar and drops lower-priority fields as the window narrows. Set `NO_COLOR` to disable color. Diagnostic logs and machine-readable output stay free of terminal formatting.

| Control | Behavior |
| --- | --- |
| `--progress auto` | Default. Update one line on an interactive stderr stream. Stay silent with `--json` or redirected stderr. |
| `--progress always` | Show progress even with JSON. Use separate lines when stderr is redirected. |
| `--progress plain` | Write a line for each update, suitable for logs. |
| `--progress never` | Disable progress. Warnings and explicit prompts remain visible. |
| `--no-keys` | Keep progress visible without consuming keyboard input. |
| `--progress-interval SECONDS` | Update at most once per interval during a phase. Default 0.25, range 0.05 to 60. Phase starts and ends always print when enabled. |
| `--progress-scope drive` | Show the active Windows drive and finish each scan phase with a line per participating drive. Non-Windows local paths share a single label. |
| `--progress-scope total` | Combine drives in a single phase estimate. |
| `--limit N` or `--summary` | Limit or hide terminal detail rows. JSON, saved reports, plans and execution scope stay complete. Review the full plan before approving it. |

The scan commands and `apply` accept these controls. `restore`, `migrate` and `drivefs` accept the progress mode and interval. Progress goes to stderr. Use `--json` for structured results on stdout.

### Reading the ETA

ETA covers the displayed drive or combined queue **for the current phase**. Dedup divides the remaining work by the rate measured over roughly the last 12 active seconds and rounds up to whole seconds. A volume joining later gets its own baseline. Pausing freezes the active clock and the recursive Drive listing deadline. The display shows `ETA --:--` during discovery, before a rate is available or after eight active seconds without progress. A completed queue with a known positive total shows `00:00`.

Checking counts candidate names, including names later skipped or collapsed into hardlink peers. Hashing counts logical bytes for matching samples and large local files with a Drive size match, including bytes resolved by cache hits or skipped after an error. Other phases use groups, actions or files. Unequal file sizes, cache hits, network delays and changes in I/O load affect the estimate. A full bar means this phase has processed its queue. Check the final warnings and skipped count.

## Scan options

These options work with `scan`, `compare`, `plan` and `one-click`.

When a Drive profile is selected, `--customize` also offers the listing timeout, parallel request count and transaction rate. The limits match `--timeout`, `--drive-checkers` and `--drive-tps`. The local worker count is independent of rclone's internal parallelism.

Use `--type video` for videos alone or `--type video,text` for a union of families. The same selection is available in the launcher and `--customize`. The default `all` includes every eligible file. Classification uses the last filename extension, ignoring case. A renamed or ambiguous file can be misclassified. For example, `.ts` is treated as video. Saved plans record the selection and reapply it during verification. Existing plans without a selection keep their original scope.

| Family | Values for `--type` |
| --- | --- |
| Media | `video`, `image`, `audio`, `subtitle` |
| Text and office | `text`, `document`, `spreadsheet`, `presentation`, `ebook`, `mail` |
| Archives and software | `archive`, `disk`, `app`, `system`, `backup` |
| Development and design | `code`, `data`, `config`, `web`, `design`, `font` |
| Remaining names | `none` for names without a suffix, `other` for unrecognized extensions |

Type selection runs before candidate matching and local content reads. It still visits directories. Exclusions and size rules remain in effect. A known hardlink with a name outside the selection can prevent the file from being eligible for cleanup.

| Option | Effect |
| --- | --- |
| `--min-size SIZE` | Inclusive lower bound. Use whole bytes or an integer followed by KB, MB, GB, TB (decimal) or KiB, MiB, GiB, TiB (binary). Default 1 MiB except for one-click with fresh settings. |
| `--include-empty` | Include zero-byte entries if the minimum permits. |
| `--keep local\|drive\|oldest\|newest\|shortest` | Choose the survivor after giving priority to protected copies. Default `local`. Ties use older modification time, shorter path and then path order. |
| `--protect PATH` | Protect a local file, tree, Drive file or remote folder. Repeat for more paths. Any protected hardlink name protects the file. |
| `--exclude PATH` | Skip a local or Drive path or subtree. Drive metadata is still listed to detect ambiguous names. Repeat for additional mirrors and sync roots. |
| `--exclude-ext EXT` | Skip the last suffix case-insensitively. Repeat as needed. `tmp` and `.TMP` are equivalent. |
| `--allow-peers` | Allow quarantine of **all** names of a hardlinked target when every name is in scope. |
| `--jobs auto` or `--jobs 1` through `--jobs 4` | Automatic mode uses up to eight local workers in total. Each volume uses one reader for rotational or unknown storage, two for nonrotational storage and four for NVMe. Batches under 2 KiB per file use one reader per volume. A fixed number sets the total local limit and overrides device detection. Use 1 to serialize local and Drive inventories. |
| `--drive-checkers N` | Parallel listing requests within the recursive rclone scan, 1 to 16, default 8. |
| `--drive-tps N` | Transaction rate limit for the recursive rclone listing, 1 to 20 per second, default 8. Lower this if the account is throttled. |
| `--cache` | Read and refresh the local digest cache in the state directory. Drive-only scans leave it untouched. A regular scan without this flag ignores the cache. |
| `--drive REMOTE` | Add one direct Google Drive profile and optional folder. See [Drive setup](drive.md). |
| `--sha256-only` | Skip Drive files without SHA-256. [Strict mode](drive.md#require-sha-256) persists in new plans and can also check an older plan at apply time. |
| `--timeout SECONDS` | Drive listing deadline from 1 through 86400. Default 3600. |

Large previews need temporary space under the state directory or its nearest existing parent. See [storage limits](design.md#state-and-limits). The one-click command always writes its review bundle. With `scan`, `compare` and `plan`, repeat `--report` for distinct, new filenames.

| Extension | Contents |
| --- | --- |
| `.html` | Self-contained [explorer](report.md) with strategy comparisons for the entire scan. |
| `.csv` | One row per duplicate entry for scans, per strategy for comparisons, or per proposed action for plans. |
| `.json` | Full report for analysis, including warnings. Only a separate `plan --save` file is accepted by `apply`. |

Review skipped counts and warnings before acting. A skipped file has not been established as unique. Up to 100 warning messages are retained. The scanner omits reserved storage, common Windows system trees, version control metadata, cloud placeholders and reparse points. It filters known sync locations, but custom mirrors should be excluded explicitly.

## Choose a strategy

```powershell
python -m dedup plan D:\Photos --strategy quarantine --save photos.plan.json --report proposed.csv
python -m dedup one-click D:\Photos --strategy ask
python -m dedup one-click D:\Photos --strategy smart-quarantine --review
python -m dedup one-click --all-drives --drive 'gdrive:' --strategy report-only
python -m dedup apply photos.plan.json
```

| Strategy | Proposed actions |
| --- | --- |
| `quarantine` | Default. Move eligible extra local copies into same-volume quarantine. |
| `hardlink` | Keep one eligible local survivor per volume and replace eligible duplicates with links. |
| `trash` | Move eligible Drive targets to Google Drive Trash. |
| `smart-quarantine` | Prefer eligible hardlinks to the group survivor and quarantine the remaining eligible local targets. |
| `smart-trash` | Prefer eligible local hardlinks and move eligible Drive targets to Trash. |
| `drive-duplicates` | Keep one Drive copy per group and send other eligible Drive copies to Trash. Ignore local files. |
| `keep-local` | Send Drive copies to Trash only when an eligible local copy survives. |
| `clean-drive` | Use `keep-local` wherever possible and `drive-duplicates` elsewhere. |
| `keep-drive` | Quarantine local copies only when a Drive copy survives. |
| `free-local` | Permanently delete eligible single-link local files after verifying the owned Drive survivor. No undo. |

The five [Drive-specific modes](drive.md#choose-where-to-recover-space) require SHA-256. They apply the keep preference within the required location. Review cannot reverse that direction. Purely local groups are untouched.

A protected survivor cannot become a hardlink source because writes through another name would change it. Protected targets are always omitted. Drive and local paths may belong to one group. For example, with `--keep drive`, quarantine can move the **last local copy** if a verified Drive copy survives. Use `--protect` to preserve required offline copies.

### One-click decisions

The launcher and `one-click --choose` default to `--strategy ask`. Choose a survivor preference before scanning. After the scan, the dialog compares eligible actions under that preference. Logical size counts the affected data. Quarantine and Drive Trash retain the bytes. A manual selection can change those counts.

The dialog suggests **Report only** if a group relies on MD5, a mixed group prefers a Drive survivor, or quarantine has no eligible targets. Otherwise it suggests a local quarantine preview. Closing this dialog or finding no duplicate groups in ask mode produces only the HTML report and `matches.csv`.

For a nonempty plan, the guided flow opens a separate confirmation window alongside the report. Check the full list and all hardlink names. Close the window to keep the preview. To apply, paste the complete hash from the original preview and click **Recheck and apply**. This starts the same locked, fresh scan and verification as `apply PLAN --execute HASH`. A batch can stop after some operations succeed. Inspect the journal before retrying.

Without `--choose` or `--strategy ask`, the CLI only saves a preview and defaults to quarantine. Explicit `--strategy report-only` skips the plan and cannot be combined with `--review`. Neither `--json` nor `--no-open` permits interactive application. One-click does not accept `--execute`.

### Decide group by group

Add `--review` to `plan` or `one-click` and read each numbered group. Type one number to keep that entry and select other eligible targets. Type `2 1 4` to keep entry 2 and select only entries 1 and 4. Press Enter to skip, or `q` to finish with preceding decisions. Review the final action list before authorizing it. A protection or blocked hardlink cannot be overridden through this prompt.

`apply PLAN` rechecks the proposal. `apply PLAN --execute HASH` performs it. Use the complete approval hash from the original trusted preview. An unchanged JSON layout is unnecessary because the approval covers the canonical data. A stale plan needs a fresh review. Details are in the [recovery guide](recovery.md).

Use [`apply PLAN --selection FILE`](report.md#apply-selected-groups) to preview groups exported from the report. Only the approval hash for that selection works with `--selection`. The `impact` field in JSON previews and results shows action counts and logical bytes by operation. Hardlink aliases count once per target.

## Save defaults

Preview the proposed settings first. Supplying `--execute SAVE` writes them.

```powershell
python -m dedup configure --keep oldest --protect D:\Originals --exclude-ext tmp
python -m dedup configure --keep oldest --protect D:\Originals --exclude-ext tmp --execute SAVE
python -m dedup configure --clear exclude-ext --execute SAVE
```

`configure` accepts `--min-size`, `--keep`, `--protect`, `--exclude` and `--exclude-ext`. Supplied list settings replace the corresponding saved lists. Omitted settings persist. Clear individual lists with `--clear protect`, `--clear exclude` or `--clear exclude-ext`. Local paths become absolute when saved. A scan adds its per-run protections and exclusions to saved safeguards. Settings cannot enable execution.

The CLI returns 0 on success, 1 for an operational error, 2 for invalid command syntax and 130 for a cooperative stop or keyboard interrupt outside a journaled batch. An interrupted journaled operation can report a batch error with its journal path. A successful inspection can include warnings, unavailable entries and collisions. Check the returned details.

## Phone discovery and backup

```powershell
python -m dedup phones
python -m dedup phones --details
python -m dedup phone-backup --phone 'Pixel 10 Pro' D:\PhoneBackup
python -m dedup phone-backup --phone-import "$HOME\Downloads\Phone Link" D:\PhoneBackup --execute BACKUP
```

| Command | Effect |
| --- | --- |
| `phones` | List `CrossDevice\<name>\storage` views and detected local transfer folders without reading files inside phone storage. |
| `phones --details` | Add file counts, total logical bytes, newest modification time, skipped counts and Windows Phone Link / CrossDevice process status. |
| `phone-backup` | Preview copying phone files absent from `DESTINATION` (deduplicating internal phone copies and skipping files matched by SHA-256 anywhere in `DESTINATION`). Add `--execute BACKUP` to copy and journal. |

`phone-backup` accepts `--type`, `--min-size`, `--include-empty`, `--exclude`,
`--exclude-ext`, `--jobs` and terminal display options (`--limit`, `--summary`,
`--progress`, `--no-keys`). See [Phone Link and Bluetooth transfers](phone.md)
for safety checks and idempotency guarantees.
