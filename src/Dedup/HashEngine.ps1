function Get-DedupFileDigest {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path)

    return [DedupMaster.Native.DedupNativeV3]::HashFile($Path, $false)
}

function Get-DedupHashSchedule {
    param([AllowEmptyCollection()][object[]]$Drives)

    $byLetter = @{}
    $queues = [ordered]@{}
    $fallback = [pscustomobject]@{
        Threshold = 1; Active = 0; Pending = [Collections.Generic.Queue[object]]::new()
    }
    $queues['unknown'] = $fallback
    foreach ($drive in $Drives) {
        if (!$drive.DriveLetter -or $null -eq $drive.DiskNumber) { continue }
        $disk = "disk:$($drive.DiskNumber)"
        $solidState = $drive.MediaType -eq 'SSD' -or ($drive.BusType -eq 'NVMe' -and $drive.MediaType -ne 'HDD')
        $threshold = if ($solidState) { 4 } else { 1 }
        if (!$queues.Contains($disk)) {
            $queues[$disk] = [pscustomobject]@{
                Threshold = $threshold; Active = 0; Pending = [Collections.Generic.Queue[object]]::new()
            }
        } else {
            # Every partition on the same disk shares the most conservative limit.
            $queues[$disk].Threshold = [Math]::Min($queues[$disk].Threshold, $threshold)
        }
        $byLetter[([string]$drive.DriveLetter).TrimEnd(':')] = $queues[$disk]
    }
    return [pscustomobject]@{ ByLetter = $byLetter; Queues = $queues; Fallback = $fallback }
}

function Invoke-DedupHashWork {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()] [object[]] $Entries,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Cache,
        [Parameter(Mandatory)] [psobject] $Statistics,
        [AllowEmptyCollection()] [object[]] $Drives,
        [string[]] $CloudRoots = @(),
        [switch] $Quick,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    if (!$Entries) { return }
    $schedule = Get-DedupHashSchedule -Drives $Drives
    $queues = $schedule.Queues
    $remaining = 0
    foreach ($entry in $Entries) {
        $CancellationToken.ThrowIfCancellationRequested()
        if (-not $Quick -and $entry.SHA256 -and $entry.MD5) { continue }
        $cacheKey = $null
        if ($entry.ChangeTime -gt 0) {
            $cacheKey = '{0}|{1}|{2}|{3}|{4}|{5}' -f $entry.FullPath.ToUpperInvariant(), $entry.SizeBytes,
                $entry.LastWriteTimeUtcTicks, $entry.VolumeRoot, $entry.InodeKey, $entry.ChangeTime
            $cached = $Cache[$cacheKey]
            if ($cached -is [System.Collections.IDictionary]) {
                if ($Quick -and $cached['QuickHash'] -match '^[0-9a-f]{64}$') {
                    $entry.QuickHash = $cached['QuickHash']
                    $Statistics.QuickCacheHits++
                    continue
                }
                if (-not $Quick -and $cached['SHA256'] -match '^[0-9a-f]{64}$' -and $cached['MD5'] -match '^[0-9a-f]{32}$') {
                    $entry.SHA256 = $cached['SHA256']
                    $entry.MD5 = $cached['MD5']
                    $Statistics.FullCacheHits++
                    continue
                }
            }
        }
        $root = [System.IO.Path]::GetPathRoot($entry.FullPath)
        $queue = $schedule.ByLetter[$root.TrimEnd('\', ':')] ?? $schedule.Fallback
        $queue.Pending.Enqueue([pscustomobject]@{ Entry = $entry; CacheKey = $cacheKey; Queue = $queue })
        $remaining++
    }
    if ($remaining -eq 0) { return }

    # Keep fewer than 64 live wait handles and use a disk-specific queue for partitioned media.
    $capacity = 0
    foreach ($queue in $queues.Values) { $capacity += [Math]::Min($queue.Threshold, $queue.Pending.Count) }
    $capacity = [Math]::Min(48, $capacity)
    $pool = [runspacefactory]::CreateRunspacePool(1, $capacity)
    $active = [Collections.Generic.List[object]]::new()
    $task = {
        param($LiteralFile, $QuickHash, $Token)
        Set-StrictMode -Version Latest
        $ErrorActionPreference = 'Stop'
        [DedupMaster.Native.DedupNativeV3]::HashFile($LiteralFile, $QuickHash, $Token)
    }
    try {
        $pool.Open()
        while ($remaining -gt 0 -or $active.Count -gt 0) {
            $CancellationToken.ThrowIfCancellationRequested()
            foreach ($queue in $queues.Values) {
                while ($queue.Active -lt $queue.Threshold -and $queue.Pending.Count -gt 0 -and $active.Count -lt $capacity) {
                    $CancellationToken.ThrowIfCancellationRequested()
                    $job = $queue.Pending.Dequeue()
                    $remaining--
                    if (-not (Test-DedupLocalPath -Path $job.Entry.FullPath -CloudRoots $CloudRoots)) {
                        $Statistics.SkippedHashes++
                        continue
                    }
                    $worker = [powershell]::Create()
                    try {
                        $worker.RunspacePool = $pool
                        $null = $worker.AddScript($task.ToString()).AddArgument($job.Entry.FullPath).AddArgument($Quick.IsPresent).AddArgument($CancellationToken)
                        $pending = $worker.BeginInvoke()
                        $active.Add([pscustomobject]@{ Job = $job; Worker = $worker; Pending = $pending })
                        $queue.Active++
                    } catch {
                        $worker.Dispose()
                        throw
                    }
                }
            }
            if ($active.Count -eq 0) { continue }
            $handles = [System.Threading.WaitHandle[]]::new($active.Count)
            for ($index = 0; $index -lt $active.Count; $index++) { $handles[$index] = $active[$index].Pending.AsyncWaitHandle }
            $finished = [System.Threading.WaitHandle]::WaitAny($handles, 500)
            if ($finished -eq [System.Threading.WaitHandle]::WaitTimeout) { continue }
            $work = $active[$finished]
            $active.RemoveAt($finished)
            $work.Job.Queue.Active--
            $entry = $work.Job.Entry
            try {
                $output = $work.Worker.EndInvoke($work.Pending)
                if ($output.Count -ne 1) { throw 'Hash worker did not return one file result.' }
                $digest = $output[0]
                $changeTimeDrift = $entry.ChangeTime -gt 0 -and $digest.Identity.ChangeTime -gt 0 -and
                    $digest.Identity.ChangeTime -ne $entry.ChangeTime
                if ($digest.Identity.InodeKey -ne $entry.InodeKey -or $digest.Identity.VolumeRoot -ne $entry.VolumeRoot -or
                    $digest.Identity.SizeBytes -ne $entry.SizeBytes -or
                    $digest.Identity.LastWriteTimeUtcTicks -ne $entry.LastWriteTimeUtcTicks -or $changeTimeDrift) {
                    throw 'File identity, length, or timestamps changed during scanning.'
                }
                if ($Quick) {
                    $entry.QuickHash = $digest.QuickHash
                    $Statistics.QuickHashes++
                }
                if ($digest.SHA256 -and $digest.MD5) {
                    $entry.SHA256 = $digest.SHA256
                    $entry.MD5 = $digest.MD5
                    $Statistics.FullHashes++
                }
                $cacheKey = $work.Job.CacheKey
                if ($cacheKey -and $digest.Identity.ChangeTime -gt 0) {
                    $cached = $Cache[$cacheKey]
                    $Cache[$cacheKey] = @{
                        QuickHash = if ($Quick) { $entry.QuickHash } elseif ($cached) { $cached['QuickHash'] } else { '' }
                        SHA256 = if ($entry.SHA256) { $entry.SHA256 } elseif ($cached) { $cached['SHA256'] } else { '' }
                        MD5 = if ($entry.MD5) { $entry.MD5 } elseif ($cached) { $cached['MD5'] } else { '' }
                        CachedAtUtc = [DateTime]::UtcNow.ToString('O')
                    }
                }
            } catch {
                $CancellationToken.ThrowIfCancellationRequested()
                $Statistics.SkippedHashes++
                Write-Verbose "Skipping hash for '$($entry.FullPath)': $($_.Exception.Message)"
            } finally {
                $work.Worker.Dispose()
            }
        }
    } finally {
        foreach ($work in $active) {
            $work.Worker.Stop()
            $work.Worker.Dispose()
        }
        $pool.Dispose()
    }
}
