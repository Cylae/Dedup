# Explore duplicates before choosing a cleanup strategy

Use this workflow when you want to answer two questions. Which copies are worth reviewing, and how would each cleanup strategy handle them?

## Run one scan

From PowerShell 7.4 or later in the repository root, choose a local folder that exists. This example includes files smaller than the default 1 MiB threshold.

```powershell
$options = @{
    LocalPaths = Join-Path $env:USERPROFILE 'Downloads'
    MinSizeMB = 0
    OutputDir = Join-Path $env:LOCALAPPDATA 'DedupMaster-Reports'
    ExportReport = $true
    ReportFormat = 'Html'
}
$review = .\DedupMaster.ps1 @options -AutoMode -AutoStrategy Compare
$review.Comparison | Format-Table -AutoSize
$review.ComparisonPath
Invoke-Item -LiteralPath $review.ScanReportPath
```

For a portable installation, replace `DedupMaster.ps1` with `DedupMasterPro.ps1`. For an HTML report alone, use `$scan = .\DedupMaster.ps1 @options -Mode Scan` and open `$scan.ReportPath`. To compare from the menu, launch `.\DedupMaster.ps1 @options`, choose **3**, then **7**. The menu reuses its current scan and leaves multi-link removal disabled.

```mermaid
flowchart LR
    Scan["One scan"] --> HTML["Duplicate explorer"]
    HTML --> Filter["Search and shortlist"]
    Filter --> CSV["Selected groups CSV"]
    Scan --> Compare["Five planner previews"]
    Compare --> Table["Comparison CSV"]
```

## Make a shortlist

1. **Start with the largest opportunities.** The default sort shows the highest potential savings first. The cards summarize every matching group across all pages. The indexed file count at the top covers the whole scan.
2. **Find a specific copy.** Search for part of a path or checksum. A match on any copy or known hardlink path brings back the entire group. Expand the group to see the suggested survivor first, followed by search matches. Use **Show more copies** for larger groups.
3. **Check the evidence.** Use **Location** to isolate mixed local and Drive groups. Under **Show**, choose **Protected copies**, **Hardlink peers** or **MD5 fallback**. MD5 fallback means at least one Drive entry lacks a SHA-256 digest. Check the original files before deciding what to keep.
4. **Save a group for review.** Select **Add to shortlist** inside an expanded group. Repeat across searches and pages. **Reset filters** preserves the shortlist.
5. **Export the full shortlist.** Reset filters, select **Shortlist** under **Show**, then choose **Export matches as CSV**. The browser downloads `Dedup_Matches.csv` with all copies in the matching groups, including the suggested survivors. Any active search or location filter narrows the export.

> [!IMPORTANT]
> Closing or reloading the tab clears the shortlist. The HTML file contains the entire original report even when you filter it. Keep it private. The explorer runs locally with JavaScript and makes no network requests. Neither the HTML file nor the downloaded CSV can authorize file operations.

## Read the comparison

Imagine two identical 8 MiB files on one NTFS volume. Each has a single name and both are unprotected. Two rows of the comparison can look like this.

| Strategy | Actions | HardlinkBytes | LocalRemovalBytes | DriveTrashBytes |
| --- | ---: | ---: | ---: | ---: |
| HardlinkOnly | 1 | 8388608 | 0 | 0 |
| QuarantineOnly | 1 | 0 | 8388608 | 0 |

**Choose one row.** Both strategies address the same 8 MiB copy. Adding them would count it twice. Hardlinking makes both names share the same data, so later edits affect both names. Quarantine keeps a separate copy on the same volume for recovery. Drive Trash also retains data.

The explorer estimates logical bytes from the scan, excluding protected copies, the suggested survivor and local files with incomplete or out-of-scope peer sets. Each comparison row applies additional strategy rules. For example, protecting the original in this example brings the hardlink count down to zero because edits through the second name would change the protected file. The other copy remains eligible for quarantine. Physical allocation and retention determine how much space actually becomes available.

## Inspect the proposed actions

Reuse a scan in the same PowerShell session to see exactly which paths a strategy selects.

```powershell
Import-Module .\DedupMasterPro.psd1
$scan = Invoke-DedupScan @options
$summary = Invoke-DedupAutoPilot -Scan $scan -AutoStrategy Compare -WhatIf
$summary.Comparison | Format-Table Strategy, Actions, Hardlinks, LocalRemovals, DriveTrash
$plan = Invoke-DedupAutoPilot -Scan $scan -AutoStrategy HardlinkOnly -WhatIf
$plan.Plan | Format-Table Action, TargetPath, SurvivorPath, SizeBytes
```

`Compare` rejects `-Live`. It returns an empty plan and writes no journal or scan snapshot. With `-WhatIf`, the comparison stays in memory. Passing `-Scan` avoids a new scan and leaves the original report unchanged. To review a batch for execution, follow the [AutoPilot approval steps](commands.md#autopilot).
