# Review a scan in your browser

Pick an existing folder and a new report filename. This example includes files
smaller than 1 MiB.

```powershell
python -m dedup scan .\samples --min-size 0 --report .\report.html
```

Open `report.html` in a browser with JavaScript enabled. Everything the page
needs is embedded in the file. The page makes no network requests and cannot
apply a plan. Keep the HTML and any CSV exports private. They can contain full
paths, checksums, Drive object IDs and warning messages.

Above 2,048 copies the page reads compressed blocks of up to 2,048 entries.
Use a current browser with gzip `DecompressionStream` support. The page shows
loading progress and checks the group and copy totals before displaying results.
The HTML contains a plan summary. The complete saved actions remain in `plan.json`
and `actions.csv` for one-click reviews.

Choose **In saved plan** to see groups with proposed actions. Expand a group
to check which copies the plan keeps, links, quarantines, permanently deletes locally or sends to Drive
Trash. The exported `PlanRole` column records each decision. A blank value
means the group has no planned action. **Report only** saves `matches.csv`
without a plan or approval hash.

[Phone reviews](phone.md) also list logical file sizes, storage by file type,
top folders, the ten largest files and backup coverage cards (**Backed up**,
**Only on phone** and **Phone duplicates**). **Includes phone** finds groups
with a phone copy anywhere in the group. **Backed up (Phone + PC/Drive)** shows
matches already present on a PC folder or Drive. **Phone only** omits matches
with a PC or Drive copy. The top panel keeps the original inventory totals while
the duplicate counts follow the active filters.

The report is a snapshot. Applying the full plan requires a separate
confirmation in Dedup. Filters and bookmarks never restrict that operation.

## Apply selected groups

With a saved plan, you can export a smaller batch from the report. Choose
**Keep preview only** in the launcher. The launcher's confirmation applies
the entire original plan.

1. Filter groups by action, location or filename. For bookmarks only, turn on
   **Shortlist**. Check the planned group count, affected size and breakdown
   by action. A group can include both quarantine and hardlink actions, for
   example. The breakdown counts both even when the filter matches only one.
2. Choose **Export selection**. Each matching group includes all its planned
   actions, even if a single filename or action matched. The download covers
   every matching page. Groups without actions are omitted.
3. Preview the downloaded selection against its original plan. Use the same
   state directory as the original scan. Check each target and survivor.

```powershell
$plan = Read-Host 'Full path to plan.json'
$selection = "$HOME\Downloads\Dedup_Selection.json"
python -m dedup apply $plan --selection $selection
```

To proceed, use the new approval hash printed by the selection preview.

```powershell
$approval = Read-Host 'Approval hash for the selection'
python -m dedup apply $plan --selection $selection --execute $approval
```

Dedup rebuilds the full plan before selecting actions. A changed plan requires
a new scan. Empty, duplicate or unknown group IDs are rejected. The hash for
the full plan and the hash for the selection are distinct. Order and pagination
do not affect approval. Keep the download private. It contains group digests
and the original plan fingerprint.

## Find the copies that matter

Use **All file types** to choose a family. The filter uses the extension of
every copy and known hardlink. A group can appear under several types.
Matching groups keep all their copies in the list and the CSV export.
**Reset filters** returns to the original scan scope. To include files
omitted at scan time, start a new scan with a broader selection.

1. Check **Scan warnings** if present. The indexed and skipped counts refer to
   the full scan. The dark panel summarizes all matching groups across pages.
2. Search for a filename, path fragment, ID or digest. A match on any copy or
   known hardlink path brings back the entire group. Choose **Mixed** to find
   groups with both local and Drive copies.
3. Expand a row. The suggested survivor comes first, then any search matches.
   Inspect modification times in UTC, file identities and checksums. Use
   **Show more copies** for groups with over 25 entries.
4. Select the bookmark beside each group to keep it on your shortlist.
   **Bookmark page** adds all groups on the current page and preserves
   bookmarks on other pages. It does not activate the shortlist filter. To
   export all bookmarked groups, choose **Reset filters**, then **Shortlist**,
   then **Export matches as CSV**. Closing or reloading the page clears the
   shortlist.

Pages contain up to 25 groups. Enter a page number above the list and press
**Enter** or **Go** to jump to it. **Escape** resets the page number field.
Use **Tab** to move between bookmarks and group headings. **Space** toggles
the focused button. Inside an expanded group, **Escape** collapses the
details and returns focus to the heading.

The download includes every copy in every matching group, including survivors
and entries on other pages. Search and filters narrow the export. The
`PeerPathsJSON` column lists known hardlink names. Cells that could start
spreadsheet formulas get a leading apostrophe. The HTML still contains the
entire scan report even after filtering.

## Read the estimates

**Distinct copies** counts one local file once, even if it has several hardlink
names. **Potential savings** adds the logical sizes of extra copies. It excludes
the suggested survivor, protected copies and files with hardlink names outside
the scan scope. Actual storage released depends on strategy, allocation and
retention.

| Filter | What to check |
| --- | --- |
| Protected copies | Protection applies to all names of the same local file. |
| Hardlink peers | Expand the list of paths sharing one file. Edits through any of these names affect all of them. |
| Incomplete coverage | At least one known hardlink name is outside the scan. The planner leaves that file in place. |
| MD5 fallback | A [Drive copy](drive.md) lacks SHA-256. Check the originals before acting. |

Expand **Compare strategies for the full scan** to see how many actions each
strategy could take. The comparison always covers the original scan, regardless
of filters. For two eligible 8 MiB local copies on one volume, a hardlink plan
and a quarantine plan can each show 8 MiB. Those rows describe alternative
ways to handle the same copy. Adding them would double-count it. Quarantine
and Drive Trash retain the bytes.
