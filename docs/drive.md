# Google Drive

Install [rclone](https://rclone.org/downloads/) 1.75 or later on a trusted local
`PATH` and configure a named [Google Drive profile](https://rclone.org/drive/).
Choose a direct Drive backend and a name at least two characters long.
An alias, a local backend or a connection string with inline options fails
validation. The profile must already work without an interactive prompt.

## Choose where to recover space

These commands save separate previews. Replace `gdrive:` with your profile.
Exclude any custom sync mirrors with `--exclude`. A synchronized folder may
lose its files when you delete the cloud copy.

```powershell
python -m dedup one-click --drive 'gdrive:' --strategy drive-duplicates
python -m dedup one-click --all-drives --drive 'gdrive:' --strategy keep-local
python -m dedup one-click --all-drives --drive 'gdrive:' --strategy clean-drive
python -m dedup one-click --all-drives --drive 'gdrive:' --strategy keep-drive
python -m dedup one-click --all-drives --drive 'gdrive:' --strategy free-local --review
```

All five modes require matching size and SHA-256. The [strategy table](commands.md#choose-a-strategy)
explains the differences. With two local copies and three Drive copies,
`drive-duplicates` proposes two Drive Trash actions. Both `keep-local` and
`clean-drive` propose three. Only `clean-drive` also handles groups with no
local match in the same run. Never add comparison rows together.

[Drive Trash still uses storage](https://support.google.com/drive/answer/2375102).
After checking your backups, review individual items in Drive before permanently
deleting them. Dedup never empties the Trash. Logical sizes can include items
that do not count toward your personal quota.

`keep-drive` stages local files for recovery. **`free-local` permanently deletes
them**, including the last local copy if eligible. It skips files with multiple
links or additional streams and requests an owner-only Drive listing before
removal. A shared file may appear in the initial scan. Both `apply` preview and
execution verify ownership of each distinct Drive survivor in the selected
deletion batch before any local removal. A second check follows each local
target hash. A later change may still interrupt a running batch. Verify
access and independent backups first. The live check cannot prevent a later
deletion or loss of account access.

## Preview a folder

```powershell
python -m dedup scan --drive 'gdrive:Photos' --timeout 120 --min-size 0
python -m dedup plan --drive 'gdrive:Photos' --strategy trash --min-size 0
```

Use a folder as the scan root. To compare local and remote copies, add the
local paths to the same command. Protect a whole remote tree with
`--protect 'gdrive:Photos/Originals'`. Folder and file names are case sensitive.
Protection also matches alternate capitalizations of the profile name.

Use `--exclude 'gdrive:Photos/Private'` to leave a Drive folder out of
matching, reports and actions. Its metadata is still listed to detect duplicate
names and IDs. Trace logs can contain those paths. An excluded root stops the
scan before listing. Saved exclusions apply during plan verification too.

The scanner checks the backend with [listremotes](https://rclone.org/commands/rclone_listremotes/)
and uses [lsjson](https://rclone.org/commands/rclone_lsjson/) to read server
metadata without fetching file contents. It skips Google Docs, shortcuts,
missing checksums, duplicate paths and repeated object IDs. The warning count
includes ambiguous entries even when one copy had unusable metadata. The
listing deadline defaults to one hour. Other commands get at most 120 seconds
each, subject to the same user timeout.

Combined scans overlap one recursive listing with local inventory. The listing
uses [rclone fast-list](https://rclone.org/drive/#fast-list) and requests pages
of up to 1,000 items. Tune parallel requests with `--drive-checkers` and the
transaction rate with `--drive-tps`. Both default to 8. These settings apply
only to recursive inventory. Live verification still checks the current
backend and every path component. Type filters run after the full metadata
listing so an excluded row can still reveal an ambiguous name or object ID.

Review groups marked `md5` especially carefully. A Drive file lacking SHA-256
may match a copy by size and MD5. A conflicting SHA-256 disqualifies that
fallback. Keep important originals independently backed up. Plans and reports
can include private paths and Drive object IDs.

## Require SHA-256

Enable **Only match Drive files with SHA-256** in the launcher or use
`--sha256-only` for a scan, comparison, plan or one-click review. This omits
Drive entries without SHA-256 before grouping and reports the skipped count.
The saved plan records the requirement and automatically repeats it on
every rebuild. The five directional modes already require SHA-256 pairs.

```powershell
python -m dedup plan --drive 'gdrive:Photos' --strategy trash --sha256-only --save photos.plan.json
python -m dedup apply photos.plan.json
```

For an older plan, `apply PLAN --sha256-only` rebuilds the original plan and
rejects the requested batch if any pair relies on MD5 alone. With
`--selection FILE`, the extra check covers just the selected actions.
Repeat the flag during execution to enforce it on an older plan. The
extra check alone does not change the approval hash.

## What a live request does

The executor checks the current backend and lists each component of the
remote path to detect duplicate names. This can read metadata about siblings
outside the scan folder. It requires the same object ID, byte count,
modification time and checksums. The client sends a single
[deletefile](https://rclone.org/commands/rclone_deletefile/) command with
Drive Trash explicitly enabled and command retries disabled.

Pause other writers first. A remote rename or replacement between the last
check and the path-based request can still change the outcome. After an
interruption, inspect the journal and Google Drive before retrying. Restore
trashed files in Google Drive while they are still available. Local quarantine
recovery does not cover remote items.

The client passes through rclone configuration variables and suppresses other
`RCLONE_*` options to prevent hidden filters or output redirection. Use a
trusted profile without global overrides. rclone manages its own credentials
and may refresh tokens in its configuration even during a preview. The
automated suite uses a local test executable and requires no account.
