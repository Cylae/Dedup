# Review and back up phone storage from Windows

Open **One-Click.cmd** and choose the source that contains your files.

| Source | What Dedup reviews |
| --- | --- |
| **Phone Link · report only** | One Android storage view exposed by Windows. Select the device name before starting. |
| **One folder + Phone Link · report only** | The same view together with a PC folder you choose, for example a photo backup. |
| **Received phone files (Bluetooth) · report only** | A local folder where you saved files received from the phone (defaults to the first discovered transfer folder when available). |

## Find an Android storage view

Connect the phone and PC to Wi-Fi. On Windows 11, open **Settings → Bluetooth
& devices → Mobile devices → Manage devices** and turn on **Show mobile device
in File Explorer**. Check that the expected files appear in Explorer. Microsoft
lists Android 11 or later and Link to Windows 1.24072.258.0 or later as
[requirements for File Explorer access](https://support.microsoft.com/en-us/windows/experience/fileexplorer/setting-up-and-using-your-phone-in-file-explorer).

Dedup looks for readable folders under `%USERPROFILE%\CrossDevice\<name>\storage`.
Windows can retain old copies after a disconnect. Run `phones --details` to
compare file counts, total sizes, newest modification timestamps, skipped items
and whether `PhoneExperienceHost.exe` and `CrossDeviceService.exe` are running.
Discovery alone cannot confirm that a connection is live. Dedup skips offline
placeholders, reparse points and inaccessible folders. Check the warnings before
relying on the counts.

## Review files received over Bluetooth or Phone Link

Bluetooth pairing alone does not give Dedup a browsable phone filesystem.
Use [Windows Bluetooth file transfer](https://support.microsoft.com/en-us/windows/hardware/bluetooth/send-and-receive-files-over-bluetooth-in-windows)
and select the folder where you saved the incoming files. You can also use
the [Phone Link transfer folder](https://support.microsoft.com/en-us/windows/apps/phonelink/seamlessly-transfer-content-between-your-devices),
normally `Downloads\Phone Link`.

`python -m dedup phones` automatically checks common transfer folders,
including `Downloads\Phone Link`, the configured Bluetooth `ExchangeFolder`
registry value (if present), `Documents\Bluetooth Folder` and
`Downloads\Bluetooth`. Only copies present on this PC are included.

## Run from PowerShell

```powershell
python -m dedup phones --details
$device = Read-Host 'Device name exactly as listed'
python -m dedup one-click --phone $device
python -m dedup one-click "$HOME\Pictures" --phone $device --type image,video
python -m dedup one-click --phone-import "$HOME\Downloads\Phone Link"
```

`scan` also accepts these options. Add `--min-size 0` to include small files
and `--report phone.html` to create a new offline report. For a combined
review, add PC paths or `--drive` with a configured profile. Phone reviews
require SHA-256 for any Drive matches. Use `--exclude` to leave out a private
folder. Keep the state directory and reports outside the selected source.

## Read the results

One-click saves `report.html` and `matches.csv` in a new review folder.
The phone panel totals the logical sizes of eligible filenames and shows:

- **Storage by file type** — logical counts and bytes per extension family.
- **Top folders** — grouped by top-level folder, second-level folder under media roots such as `DCIM/Camera`, and third-level folder under `Android/...`.
- **Largest files** — the ten largest eligible files in the selected view.
- **Coverage cards** — internal duplicates on the phone and, when compared against a PC folder or Google Drive, how many files and bytes are **Backed up** versus **Only on phone**.

Those totals describe the inventory before duplicate cleanup. They cannot tell
you the device capacity, available space or how many bytes an operation on the
phone would reclaim. The PC file count includes phone files accessible through
Windows.

Use **Includes phone** to see groups with at least one phone copy, **Backed up
(Phone + PC/Drive)** to show matches already present on a PC folder or Drive, or
**Phone only** to show matches entirely within the selected phone source.
Changing filters leaves the inventory totals unchanged. Exported CSV rows
use `phone` as the source for both linked views and transfers.

## Verified incremental phone backup

Use `phone-backup` to copy phone files that do not yet exist in a local backup
folder. Dedup matches content by full SHA-256 against the destination folder,
so files already stored under another filename or subfolder are skipped.
Internal duplicates on the phone are copied only once.

Preview first (no files copied and no journal created):

```powershell
python -m dedup phone-backup --phone $device D:\PhoneBackup
```

Execute after reviewing the preview:

```powershell
python -m dedup phone-backup --phone $device D:\PhoneBackup --execute BACKUP
```

The same command works for Bluetooth and Phone Link transfer folders using
`--phone-import FOLDER`. With fresh settings, the default minimum size is 0
bytes; pass `--type`, `--min-size`, `--include-empty`, `--exclude` or
`--exclude-ext` to narrow the backup.

Safety guarantees:

- Copies stream to a temporary file, flush and `fsync`, verify length and SHA-256, recheck source identity and timestamps, preserve modification time without copying read-only attributes, and atomically rename without overwriting existing files.
- Pre-existing destination paths with different content, overlapping or `CrossDevice` destinations, excluded paths and Windows case-colliding filenames abort before any file is written.
- Running `phone-backup --execute BACKUP` a second time is idempotent: already backed-up files are skipped and no journal is opened when nothing needs copying.
- Each copied file is recorded as a `backup` entry in the session journal (`dedup sessions --details`). Because source files are never moved or deleted, `backup` entries are not recovery candidates.

## Clean up the PC transfer folder after backing up

Once a Bluetooth or Phone Link transfer folder has been backed up to your PC
archive, you can inspect and safely quarantine duplicates in that local inbox
with normal Dedup commands (for example `python -m dedup plan D:\PhoneBackup "$HOME\Downloads\Phone Link" --protect D:\PhoneBackup`).

Normal local scans and cleanup plans exclude the current profile's
`CrossDevice` tree. Use the Android file manager to review and delete originals
on the phone after verifying your independent backups.
