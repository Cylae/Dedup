# Google Drive

Install [rclone](https://rclone.org/downloads/) 1.75 or later on a trusted local
`PATH` and configure a named [Google Drive profile](https://rclone.org/drive/).
Choose a direct Drive backend and a name at least two characters long.
An alias, a local backend or a connection string with inline options fails
validation. The profile must already work without an interactive prompt.

## Preview a folder

```powershell
python -m dedup scan --drive 'gdrive:Photos' --timeout 120 --min-size 0
python -m dedup plan --drive 'gdrive:Photos' --strategy trash --min-size 0
```

Use a folder as the scan root. To compare local and remote copies, add the
local paths to the same command. Protect a whole remote tree with
`--protect 'gdrive:Photos/Originals'`. Folder and file names are case sensitive.
Protection also matches alternate capitalizations of the profile name.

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
