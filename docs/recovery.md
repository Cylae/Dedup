# Changes and recovery

Back up irreplaceable files before applying a plan. Pause other writers and sync clients. Dedup coordinates processes using the same state directory. Another program can still modify names, files or directories.

## Understand what moves

| Action | On success | Recovery |
| --- | --- | --- |
| Local quarantine | Each selected name moves to a sibling `.dedup-quarantine\OPERATION_ID` on its original volume. | Restore it using the local session journal. The data still occupies storage. |
| Hardlink | The target becomes another name for the survivor. An independent staged copy is discarded after link verification. | Completed swaps have no local undo. A retained backup from an interrupted swap may be recoverable. |
| Permanent local deletion | The staged single-link file is discarded after verification. | No undo after success. An interrupted intent with a retained stage can be restored. |
| Drive Trash | The client asks Google Drive to trash the verified object. | Use Google Drive while the object is retained. |
| Folder migration | A verified new tree remains at the destination and the source moves to quarantine. | Restore the source. The destination remains available. |
| DriveFS staging | Each eligible account cache moves to quarantine while Drive is closed. | Quit Drive before restoring the original cache. |

Logical byte totals estimate duplicate content. Actual disk use depends on retention, hardlinks, compression and allocation. Removing a journal does not free quarantined data. Keep staged files and their journals together.

**Hardlinks share data and access rules.** Later edits through either name change the same file. On Windows, the planner requires the same NTFS volume, distinct file identities, a single-link target, compatible owner, group and access controls, ordinary attributes, no named streams and room within the 1,023-link limit. The survivor cannot be protected or have names outside the scan. Use quarantine when copies need to stay independent.

## Inspect an interrupted batch

Before applying a plan, Dedup checks each selected local staging directory
for policy conflicts and existing non-directory occupants. The read-only
`apply PLAN` preview runs the same checks. Free space, permissions and files
can change during execution. This check cannot guarantee an atomic batch.

The executor flushes an intent to a new journal before each change. After success it flushes a matching completion record. A failure can leave completed actions and a final intent whose outcome is uncertain. Use the journal named in the error. Keep the same `--state` directory if you chose a custom one.

```powershell
python -m dedup sessions
python -m dedup sessions --details
$journal = Read-Host 'Full path to the original session journal'
python -m dedup restore $journal
```

Use `sessions --details` to validate journals and count actions without
accessing the staged data or Google Drive. A completed operation has both
an intent and a matching completion record. An uncertain operation has
only an intent. It may have finished before the interruption. The counts
refer to journal records, so quarantining several hardlink names can
produce several records for one file.

If the sessions directory has never been created, the list is empty.
If Dedup cannot list the directory, it reports an error. When a single
journal fails validation, the other journals still appear with their counts.

Recovery candidates include quarantine, migration and DriveFS records plus
interrupted hardlink replacements and permanent deletions. The count stays
the same after a subsequent restore. Use `restore JOURNAL` to check which
staged items still exist and can be recovered. Check uncertain Drive
operations in Google Drive before taking further action.

The preview checks the staged object against its recorded identity, length and SHA-256 or tree fingerprint. It walks eligible operations in reverse order. A torn final line is ignored. A malformed complete record stops recovery.

The message **Original operation uncertain** means the original journal has
an intent without a completion record. The current recovery status can still
be `ready` if Dedup verifies the staged data and the destination is vacant.

| Status | Meaning |
| --- | --- |
| `ready` | Staged data verified and the requested destination is vacant. |
| `collision` | Another entry occupies the destination. Dedup leaves it untouched. |
| `unavailable` | Staged data is absent. It might already be restored or the move may never have happened. |
| `rejected` | Verification failed. Read the reason and preserve the staged data. |
| `restored` | The verified move completed and was recorded in its own journal. |

## Restore a selection

Copy a ready ID from the preview. Repeat `--id` to select more than one. Unknown and duplicate IDs stop the request before any file moves. Every selected item must be ready.

```powershell
$id = Read-Host 'Operation ID'
python -m dedup restore $journal --id $id --execute RESTORE
```

Omitting `--id` restores **all entries ready at the time of the live command**. An earlier preview does not freeze this set. A changed destination can still block a later move. Review every returned status.

### Preserve a file that already exists

To recover a staged file under a different name, supply one ID and an unused path on the same volume. This option is unavailable for directory restores.

```powershell
$alternate = Read-Host 'Vacant path for the restored copy'
python -m dedup restore $journal --id $id --to $alternate
python -m dedup restore $journal --id $id --to $alternate --execute RESTORE
```

## Move a directory

```powershell
python -m dedup migrate D:\Photos E:\Photos
python -m dedup migrate D:\Photos E:\Photos --execute MIGRATE
```

Choose a new, non-overlapping destination with at least the source size plus 100 MiB free. Keep state outside both trees. Dedup rejects protected or excluded paths, nonempty recovery storage, hardlinked files, junctions, symbolic links and named streams. An empty quarantine folder left by a previous restore is skipped.

A saved extension exclusion stops the entire migration if a matching file
is found. Restore checks the current exclusions on file destinations and
inside migrated trees. It also checks for protected or excluded descendants
of both the staged directory and its destination before moving the tree.
An explicitly protected staged file remains in quarantine. The DriveFS cache is
handled as a unit and uses directory protections rather than extension filters.

Every file is copied into a newly created path. Dedup compares names, file lengths, SHA-256 digests and empty directories, then rechecks the source before and after staging it. A copy failure can leave a partial destination. Preserve the source and inspect that destination before retrying. The copy preserves file times where supported. It does not duplicate Windows security descriptors or guarantee identical filesystem metadata. Choose destination permissions carefully.

## Drive for desktop

```powershell
python -m dedup drivefs
python -m dedup drivefs --root D:\Diagnostics\DriveFS
```

An explicit root is for inspection only. Live discovery checks machine policy, user settings, machine settings and finally the standard local application data path. It selects each account's `content_cache` directory.

**Check that uploads have finished and quit Drive for desktop first.** A cache may contain the only copy of a pending edit. The command refuses to proceed if it cannot establish that the client has stopped. It never kills or restarts the client.

```powershell
python -m dedup drivefs --execute PURGE
```

This stages caches and retains their bytes. Restart Drive yourself after review. If the client recreates a cache, restoration reports a collision until its destination is vacant.
