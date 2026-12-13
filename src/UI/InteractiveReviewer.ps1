function Get-DedupReviewIndex {
    param([string]$Text, [int]$Count)

    $number = 0
    if (-not [int]::TryParse($Text.Trim(), [ref]$number) -or $number -lt 1 -or $number -gt $Count) {
        throw "Enter a copy number from 1 to $Count."
    }
    return ($number - 1)
}

function Get-DedupReviewPlan {
    param([object]$Group, [object[]]$Entries, [string]$Command, [string]$KeepPolicy)

    if ($Entries.Count -lt 2) { throw 'SAFETY_ABORT: At least two active copies are required.' }
    $hardlink = $false
    if ($Command -eq 'a') {
        $canonical = Select-DedupSurvivor -Entries $Entries -KeepPolicy $KeepPolicy
        $targets = @($Entries | Where-Object { $_ -ne $canonical -and -not $_.IsProtected })
    } elseif ($Command -match '^d\s+(\d+(?:\s*,\s*\d+)*)$') {
        $indices = @($Matches[1] -split ',' | ForEach-Object { Get-DedupReviewIndex -Text $_ -Count $Entries.Count } | Sort-Object -Unique)
        $remaining = @(
            for ($index = 0; $index -lt $Entries.Count; $index++) {
                if ($index -notin $indices) { $Entries[$index] }
            }
        )
        if (-not $remaining.Count) { throw 'SAFETY_ABORT: This selection would remove the last active copy.' }
        $canonical = Select-DedupSurvivor -Entries $remaining -KeepPolicy $KeepPolicy
        $targets = @($Entries[$indices])
    } elseif ($Command -match '^(?:(?<Command>[kh])\s+)?(?<Number>\d+)$') {
        $hardlink = $Matches['Command'] -eq 'h'
        $canonical = $Entries[(Get-DedupReviewIndex -Text $Matches['Number'] -Count $Entries.Count)]
        $targets = @($Entries | Where-Object { $_ -ne $canonical })
        if ($hardlink) {
            $targets = @($targets | Where-Object { Test-DedupCanHardlink -Survivor $canonical -Target $_ } |
                    Select-Object -First ([Math]::Max((1023 - $canonical.LinkCount), 1)))
        }
    } else {
        throw 'Unknown review command.'
    }

    foreach ($target in $targets) {
        if ($target.Source -eq 'Local' -and ($target.LinkCount -ne $target.InScopePeerPaths.Count -or -not $target.IsPeerGraphComplete)) {
            Write-Information "Skipped incomplete or out-of-scope peer graph for $($target.FullPath)." -InformationAction Continue
            continue
        }
        $action = if ($hardlink) { 'HardlinkLocal' } elseif ($target.Source -eq 'Drive') { 'TrashDrive' } else { 'QuarantineLocal' }
        ConvertTo-DedupPlanRow -Group $Group -Survivor $canonical -Target $target -Action $action -AllowPeerRemoval
    }
}

function Show-DedupReviewGroup {
    param([object]$Group, [object[]]$Entries, [string]$KeepPolicy, [int]$Position, [int]$Total)

    $canonical = Select-DedupSurvivor -Entries $Entries -KeepPolicy $KeepPolicy
    Write-Information ("Group {0} of {1}  {2}  {3} per copy" -f $Position, $Total, $Group.Kind, (Format-DedupIecSize $Group.SizeBytes)) -InformationAction Continue
    for ($index = 0; $index -lt $Entries.Count; $index++) {
        $entry = $Entries[$index]
        $badges = [System.Collections.Generic.List[string]]::new()
        if ($entry -eq $canonical) { $badges.Add('[AUTO-KEEP]') }
        if ($entry.IsProtected) { $badges.Add('[PROTECTED]') }
        if ($entry.Source -eq 'Local' -and $entry.FileSystem -eq 'NTFS') { $badges.Add("[$($entry.LinkCount) NTFS peer paths]") }
        if ($entry.Source -eq 'Local' -and (-not $entry.IsPeerGraphComplete -or $entry.LinkCount -ne $entry.InScopePeerPaths.Count)) {
            $badges.Add('[peer coverage incomplete]')
        }
        if ($entry.Source -eq 'Local' -and $entry.LinkCount -gt 1) { $badges.Add('[one link removed frees 0 bytes]') }
        Write-Information ("  {0}. {1}  {2}  {3}" -f ($index + 1), $entry.Source, $entry.FullPath, ($badges -join ' ')) -InformationAction Continue
    }
}

function Open-DedupReviewExplorer {
    param([object]$Entry, [string[]]$CloudRoots)

    if ($Entry.Source -ne 'Local' -or -not (Test-DedupLocalPath -Path $Entry.FullPath -CloudRoots $CloudRoots)) {
        throw 'Explorer selection requires a safe local path.'
    }
    $explorer = Join-Path $env:SystemRoot 'explorer.exe'
    Start-Process -FilePath $explorer -ArgumentList ('/select,"{0}"' -f $Entry.FullPath)
}

function Invoke-DedupInteractiveReview {
    param(
        [Parameter(Mandatory)][object]$Scan,
        [switch]$Live,
        [string]$StateDirectory = (Get-DedupStateDirectory),
        [string]$LocalDeleteMode = 'Quarantine',
        [string[]]$ProtectedPaths,
        [string[]]$CustomCloudExclusions
    )

    $filter = Read-Host 'Filter (1 All, 2 Local-only, 3 Cross Local+Drive, 4 Drive-only)'
    $kind = switch ($filter) { '2' { 'LocalOnly' } '3' { 'Cross' } '4' { 'DriveOnly' } }
    $groups = @($Scan.Groups | Where-Object {
            (-not $kind -or $_.Kind -eq $kind) -and @($_.Entries | Where-Object { -not $_.Deleted }).Count -gt 1
        } |
            Sort-Object -Stable -Property @{ Expression = { $_.RecoverableBytes }; Descending = $true }, 'Id')
    $position = 0
    while ($position -lt $groups.Count) {
        $group = $groups[$position]
        $entries = @($group.Entries | Where-Object { -not $_.Deleted })
        if ($entries.Count -lt 2) { $position++; continue }
        Show-DedupReviewGroup -Group $group -Entries $entries -KeepPolicy $Scan.KeepPolicy -Position ($position + 1) -Total $groups.Count
        $command = ([string](Read-Host 'N/k N keep | h N hardlink | d N,M remove | o N Explorer | p N peers | a auto | s skip | b back | q quit')).Trim()
        if ($command -eq 'q') { break }
        if ($command -eq 'b') {
            for ($previous = $position - 1; $previous -ge 0; $previous--) {
                if (@($groups[$previous].Entries | Where-Object { -not $_.Deleted }).Count -gt 1) {
                    $position = $previous
                    break
                }
            }
            continue
        }
        if (-not $command -or $command -eq 's') { $position++; continue }

        try {
            if ($command -match '^(o|p)\s+(\d+)$') {
                $entry = $entries[(Get-DedupReviewIndex -Text $Matches[2] -Count $entries.Count)]
                if ($Matches[1] -eq 'p') {
                    if ($entry.Source -ne 'Local') {
                        Write-Information 'Drive entries have no NTFS peers.' -InformationAction Continue
                    } else {
                        $description = "Peer paths found: $($entry.PeerPaths.Count) of $($entry.LinkCount). In scan scope: $($entry.InScopePeerPaths.Count)."
                        Write-Information $description -InformationAction Continue
                        foreach ($peer in $entry.PeerPaths) { Write-Information "  $peer" -InformationAction Continue }
                    }
                } else {
                    Open-DedupReviewExplorer -Entry $entry -CloudRoots $Scan.CloudRoots
                }
                continue
            }
            $plan = @(Get-DedupReviewPlan -Group $group -Entries $entries -Command $command -KeepPolicy $Scan.KeepPolicy)
            if (-not $plan.Count) {
                Write-Information 'No eligible copies for this action.' -InformationAction Continue
                continue
            }
            $planText = $plan | Format-Table Action, TargetPath, SurvivorPath, SizeBytes, PeerCount, HardlinkReclaimableLogicalBytes -Wrap | Out-String -Width 180
            Write-Information $planText -InformationAction Continue
            if (-not $Live) {
                Write-Information 'Dry-run preview. No files moved or linked.' -InformationAction Continue
                $position++
                continue
            }

            $override = $null
            $protected = $entries | Where-Object {
                $_.IsProtected -and ($_.FullPath -in $plan.TargetPath -or
                    ($_.FullPath -in $plan.SurvivorPath -and $plan[0].Action -eq 'HardlinkLocal'))
            }
            if ($protected) {
                $override = Read-Host 'This plan touches protected paths. Type OVERRIDE to continue'
                if (![string]::Equals($override, 'OVERRIDE', [StringComparison]::Ordinal)) { continue }
            }
            $peers = [bool]($plan | Where-Object { $_.TargetSource -eq 'Local' -and $_.PeerCount -gt 1 })
            if ($peers) {
                $allow = Read-Host 'This will move all in-scope paths for each selected hardlinked inode. Type PEERS to continue'
                if (![string]::Equals($allow, 'PEERS', [StringComparison]::Ordinal)) { continue }
            }
            $token = Read-Host 'Type EXECUTE to apply this plan'
            $arguments = @{
                Scan = $Scan
                Plan = $plan
                Live = $true
                ExecutionToken = $token
                LocalDeleteMode = $LocalDeleteMode
                ProtectedPaths = $ProtectedPaths
                CustomCloudExclusions = $CustomCloudExclusions
                StateDirectory = $StateDirectory
                OverrideToken = $override
                AllowPeerRemoval = $peers
                PersistScan = $true
            }
            $result = Invoke-DedupActionBatch @arguments
            if ($result.ScanSnapshotError) { Write-Warning "Scan snapshot could not be saved. $($result.ScanSnapshotError)" }
            Write-Information "Completed $($result.Results.Count) operations. Manifest $($result.WalPath)" -InformationAction Continue
            $position++
        } catch {
            Write-Warning $_.Exception.Message
        }
    }
    $Scan
}
