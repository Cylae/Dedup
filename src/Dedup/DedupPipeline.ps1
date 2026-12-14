function Add-DedupSizeEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [Collections.Generic.Dictionary[long, Collections.Generic.List[object]]] $Buckets,
        [Parameter(Mandatory)] [psobject] $Entry
    )

    if (-not $Buckets.ContainsKey($Entry.SizeBytes)) {
        $Buckets[$Entry.SizeBytes] = [Collections.Generic.List[object]]::new()
    }
    $Buckets[$Entry.SizeBytes].Add($Entry)
}

function ConvertTo-DedupGroup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object[]] $Entries,
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [string] $KeepPolicy
    )

    $ordered = @($Entries | Sort-Object -Stable -Culture 'en-US' -CaseSensitive -Property Source, FullPath)
    $survivor = Select-DedupSurvivor -Entries $ordered -KeepPolicy $KeepPolicy
    $localBytes = 0L
    $driveBytes = 0L
    $localCount = 0
    foreach ($entry in $ordered) {
        if ($entry.Source -eq 'Local') { $localCount++ }
        if ($entry -eq $survivor -or $entry.IsProtected) { continue }
        if ($entry.Source -eq 'Drive') {
            $driveBytes += $entry.SizeBytes
        } elseif ($entry.IsPeerGraphComplete -and $entry.InScopePeerPaths.Count -eq $entry.LinkCount) {
            $localBytes += $entry.SizeBytes
        }
    }
    $kind = if ($localCount -eq 0) { 'DriveOnly' } elseif ($localCount -eq $ordered.Count) { 'LocalOnly' } else { 'Cross' }
    [pscustomobject]@{
        Id = $Id
        Kind = $kind
        Entries = $ordered
        Survivor = $survivor
        SizeBytes = $survivor.SizeBytes
        RecoverableBytes = $localBytes + $driveBytes
        PotentialLocalBytes = $localBytes
        PotentialDriveBytes = $driveBytes
    }
}

function Get-DedupChecksumGroup {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()] [object[]] $Entries,
        [Parameter(Mandatory)] [string] $KeepPolicy
    )

    $shaGroups = @{}
    $shaByMd5 = @{}
    $md5Only = @{}
    foreach ($entry in $Entries) {
        if ($entry.SHA256) {
            $shaKey = "$($entry.SizeBytes)|SHA256|$($entry.SHA256)"
            if (-not $shaGroups.ContainsKey($shaKey)) { $shaGroups[$shaKey] = [Collections.Generic.List[object]]::new() }
            $shaGroups[$shaKey].Add($entry)
            if ($entry.MD5) {
                $md5Key = "$($entry.SizeBytes)|MD5|$($entry.MD5)"
                if (-not $shaByMd5.ContainsKey($md5Key)) { $shaByMd5[$md5Key] = [Collections.Generic.HashSet[string]]::new() }
                $null = $shaByMd5[$md5Key].Add($shaKey)
            }
        } elseif ($entry.Source -eq 'Drive' -and $entry.MD5) {
            $md5Key = "$($entry.SizeBytes)|MD5|$($entry.MD5)"
            if (-not $md5Only.ContainsKey($md5Key)) { $md5Only[$md5Key] = [Collections.Generic.List[object]]::new() }
            $md5Only[$md5Key].Add($entry)
        }
    }

    foreach ($md5Key in $md5Only.Keys) {
        $weak = $md5Only[$md5Key]
        $strongKeys = $shaByMd5[$md5Key]
        if ($strongKeys -and $strongKeys.Count -gt 1) { continue }
        if ($strongKeys -and $strongKeys.Count -eq 1) {
            $shaKey = @($strongKeys)[0]
            $strong = $shaGroups[$shaKey]
            $mismatched = @($strong | Where-Object { $_.MD5 -ne $weak[0].MD5 })
            if ($mismatched.Count -eq 0) {
                $strong.AddRange($weak)
                continue
            }
        }
        if ($weak.Count -gt 1) { ConvertTo-DedupGroup -Entries $weak.ToArray() -Id $md5Key -KeepPolicy $KeepPolicy }
    }
    foreach ($shaKey in $shaGroups.Keys) {
        $strong = $shaGroups[$shaKey]
        if ($strong.Count -gt 1) { ConvertTo-DedupGroup -Entries $strong.ToArray() -Id $shaKey -KeepPolicy $KeepPolicy }
    }
}

function Write-DedupScanCsv {
    param([string]$Path, [object[]]$Groups, [string[]]$CloudRoots)

    New-DedupSafeDirectory -Path ([IO.Path]::GetDirectoryName($Path)) -CloudRoots $CloudRoots
    if (!(Test-DedupLocalPath -Path $Path -CloudRoots $CloudRoots -AllowMissing)) {
        throw "SAFETY_ABORT: Unsafe CSV output path: $Path"
    }

    $full = [DedupMaster.Native.DedupNativeV3]::LongPath($Path)
    $temporary = "$full.$([guid]::NewGuid().ToString('N')).tmp"
    $created = $false
    try {
        $stream = [IO.FileStream]::new($temporary, 'CreateNew', 'Write', 'None', 65536, 'WriteThrough')
        $created = $true
        try {
            $writer = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new($false, $true), 65536, $true)
            try {
                $writer.WriteLine('GroupId,Kind,Source,Path,SizeBytes,ModifiedUtc,LinkCount,IsSurvivor,IsProtected')
                $Groups | ForEach-Object {
                    $group = $_
                    foreach ($entry in $group.Entries) {
                        $displayPath = [string]$entry.FullPath
                        if ($displayPath -match '^[\t\r\n]|^\s*[=+@-]') { $displayPath = "'$displayPath" }
                        [pscustomobject]@{
                            GroupId = $group.Id
                            Kind = $group.Kind
                            Source = $entry.Source
                            Path = $displayPath
                            SizeBytes = $entry.SizeBytes
                            ModifiedUtc = $entry.ModifiedUtc
                            LinkCount = $entry.LinkCount
                            IsSurvivor = $entry -eq $group.Survivor
                            IsProtected = $entry.IsProtected
                        }
                    }
                } | ConvertTo-Csv -NoTypeInformation | Select-Object -Skip 1 | ForEach-Object { $writer.WriteLine($_) }
                $writer.Flush()
                $stream.Flush($true)
            } finally { $writer.Dispose() }
        } finally { $stream.Dispose() }
        [IO.File]::Move($temporary, $full)
    } finally {
        if ($created -and [IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Invoke-DedupScan {
    <#
    .SYNOPSIS
    Finds matching local files and Google Drive objects by exact size and checksum.
    .DESCRIPTION
    Scans safe local paths and Google Drive metadata, and returns duplicate groups with hardlink peers and survivor choices.
    RecoverableBytes is the logical byte total for eligible fully removable copies before accounting for retention and allocation.
    The default scan reads existing scan state. Use Live and the exact EXECUTE token to persist new scan state.
    ExportReport writes JSON by default. Choose ReportFormat Csv for a row per duplicate entry.
    .EXAMPLE
    Invoke-DedupScan -LocalPaths 'D:\Archives', 'E:\Backup' -DriveRemote 'gdrive:Archives' -MinSizeMB 1
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [AllowEmptyCollection()] [string[]] $LocalPaths,
        [string] $DriveRemote,
        [ValidateRange(0.0, 8796093022207.0)] [double] $MinSizeMB,
        [switch] $IncludeEmpty,
        [string[]] $ProtectedPaths,
        [string[]] $ExcludedExtensions,
        [string[]] $CustomCloudExclusions,
        [ValidateSet('Newest', 'Oldest', 'LocalFirst', 'DriveFirst', 'ShortestPath')] [string] $KeepPolicy,
        [string] $OutputDir,
        [switch] $ExportReport,
        [switch] $Live,
        [string] $ExecutionToken,
        [string] $StateDirectory,
        [ValidateRange(1, 86400)] [int] $DriveTimeoutSeconds = 3600,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None,
        [ValidateSet('Json', 'Csv')] [string] $ReportFormat = 'Json'
    )

    $CancellationToken.ThrowIfCancellationRequested()
    $writeState = Confirm-DedupExecution -Live:$Live -ExecutionToken $ExecutionToken -RequiredToken EXECUTE
    if ($PSBoundParameters.ContainsKey('DriveRemote') -and [string]::IsNullOrWhiteSpace($DriveRemote)) {
        throw 'SAFETY_ABORT: DriveRemote cannot be empty. Omit it for a local scan.'
    }
    $config = Get-DedupConfig -StateDirectory $StateDirectory -CustomCloudExclusions $CustomCloudExclusions
    if (-not $PSBoundParameters.ContainsKey('MinSizeMB')) { $MinSizeMB = $config.MinSizeMB }
    if (-not $PSBoundParameters.ContainsKey('KeepPolicy')) { $KeepPolicy = $config.KeepPolicy }
    # Per-scan options can extend the saved safeguards. Only configuration editing can remove them.
    $ProtectedPaths = @($config.ProtectedPaths) + ($ProtectedPaths ?? @())
    $ExcludedExtensions = @($config.ExcludedExtensions) + ($ExcludedExtensions ?? @())
    $CustomCloudExclusions = @($config.CustomCloudExclusions) + ($CustomCloudExclusions ?? @())
    $minSizeBytes = [long][Math]::Ceiling($MinSizeMB * 1MB)
    $extensions = @(ConvertTo-DedupExtensions -Extensions $ExcludedExtensions)
    $cloudRoots = @(Get-DedupCloudRoots -CustomCloudExclusions $CustomCloudExclusions)
    $StateDirectory = Get-DedupStateDirectory -StateDirectory $StateDirectory -CloudRoots $cloudRoots
    Assert-DedupStateScope -StateDirectory $StateDirectory -CloudRoots $cloudRoots
    $ProtectedPaths = @(Resolve-DedupProtectedPath -ProtectedPaths $ProtectedPaths -CloudRoots $cloudRoots)
    $defaultLocalScan = !$PSBoundParameters.ContainsKey('LocalPaths') -and !$PSBoundParameters.ContainsKey('DriveRemote')
    $drives = @()
    if ($defaultLocalScan -or $LocalPaths) {
        $drives = @((Get-DedupStorageTopology -CloudRoots $cloudRoots).Drives)
    }
    if ($defaultLocalScan) {
        $LocalPaths = @($drives | Where-Object { $_.DriveType -eq 3 -and -not $_.IsCloud } | ForEach-Object Path)
    }
    $cache = Read-DedupHashCache -StateDirectory $StateDirectory -CloudRoots $cloudRoots
    $statistics = [pscustomobject]@{
        LocalIndexed = 0; DriveIndexed = 0; SizeBuckets = 0; CandidateInodes = 0; ExistingHardlinkPeers = 0
        ExistingHardlinkSavingsBytes = 0L; QuickHashes = 0; FullHashes = 0; QuickCacheHits = 0
        FullCacheHits = 0; SkippedHashes = 0; DuplicateGroups = 0; RecoverableBytes = 0L
    }

    $buckets = [Collections.Generic.Dictionary[long, Collections.Generic.List[object]]]::new()
    Get-DedupLocalInventory -Paths @($LocalPaths | Where-Object { $_ }) -CloudRoots $cloudRoots -MinSizeBytes $minSizeBytes `
        -IncludeEmpty:$IncludeEmpty -ExcludedExtensions $extensions -StateDirectory $StateDirectory -CancellationToken $CancellationToken | ForEach-Object {
        Add-DedupSizeEntry -Buckets $buckets -Entry $_
        $statistics.LocalIndexed++
    }
    if ($DriveRemote) {
        $objects = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
        $ambiguousIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $pathIds = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
        $idPaths = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
        Get-DedupDriveInventory -Remote $DriveRemote -CloudRoots $cloudRoots -MinSizeBytes $minSizeBytes -IncludeEmpty:$IncludeEmpty `
            -ProtectedPaths $ProtectedPaths -ExcludedExtensions $extensions -TimeoutSeconds $DriveTimeoutSeconds `
            -CancellationToken $CancellationToken | ForEach-Object {
            if (!$_.FullPath) {
                if ($_.DriveId) { $null = $ambiguousIds.Add($_.DriveId) }
                return
            }
            if ($pathIds.ContainsKey($_.FullPath) -and $pathIds[$_.FullPath] -cne $_.DriveId) {
                $null = $ambiguousIds.Add($pathIds[$_.FullPath])
                $null = $ambiguousIds.Add($_.DriveId)
            }
            $pathIds[$_.FullPath] = $_.DriveId
            if ($_.DriveId) {
                if ($idPaths.ContainsKey($_.DriveId) -and $idPaths[$_.DriveId] -cne $_.FullPath) {
                    $null = $ambiguousIds.Add($_.DriveId)
                }
                $idPaths[$_.DriveId] = $_.FullPath
            }
            if ($_.Entry) {
                $prior = $objects[$_.DriveId]
                if ($prior -and ($prior.FullPath -cne $_.FullPath -or $prior.SizeBytes -ne $_.Entry.SizeBytes -or $prior.MD5 -ne $_.Entry.MD5 -or
                        $prior.SHA256 -ne $_.Entry.SHA256 -or $prior.LastWriteTimeUtcTicks -ne $_.Entry.LastWriteTimeUtcTicks)) {
                    $null = $ambiguousIds.Add($_.DriveId)
                }
                if (-not $prior -or [string]::CompareOrdinal($_.FullPath, $prior.FullPath) -lt 0) {
                    $objects[$_.DriveId] = $_.Entry
                }
            }
        }
        foreach ($entry in $objects.Values) {
            if ($ambiguousIds.Contains($entry.DriveId)) { continue }
            Add-DedupSizeEntry -Buckets $buckets -Entry $entry
            $statistics.DriveIndexed++
        }
    }

    $statistics.SizeBuckets = $buckets.Count
    $quickWork = [Collections.Generic.List[object]]::new()
    $fullWork = [Collections.Generic.List[object]]::new()
    $remoteWork = [Collections.Generic.List[object]]::new()
    foreach ($bucket in $buckets.Values) {
        $CancellationToken.ThrowIfCancellationRequested()
        if ($bucket.Count -lt 2) { continue }
        $driveEntries = @($bucket | Where-Object Source -EQ 'Drive')
        $localEntries = @($bucket | Where-Object Source -EQ 'Local')
        $inodes = @(Get-DedupInodeGroup -Entries $localEntries -CloudRoots $cloudRoots -ProtectedPaths $ProtectedPaths `
                -ExcludedExtensions $extensions -StateDirectory $StateDirectory -CancellationToken $CancellationToken)
        $statistics.CandidateInodes += $inodes.Count
        foreach ($inode in $inodes) {
            $extraLinks = [Math]::Max(0, $inode.PeerPaths.Count - 1)
            $statistics.ExistingHardlinkPeers += $extraLinks
            $statistics.ExistingHardlinkSavingsBytes += $extraLinks * $inode.SizeBytes
        }
        if ($driveEntries.Count + $inodes.Count -lt 2) { continue }
        if ($driveEntries.Count) {
            $remoteWork.AddRange($driveEntries)
            $fullWork.AddRange($inodes)
        } else {
            $quickWork.AddRange($inodes)
        }
    }
    Invoke-DedupHashWork -Entries $quickWork.ToArray() -Cache $cache -Statistics $statistics -Drives $drives `
        -CloudRoots $cloudRoots -Quick -CancellationToken $CancellationToken
    $quickBuckets = @{}
    foreach ($entry in $quickWork) {
        if (-not $entry.QuickHash) { continue }
        $quickKey = "$($entry.SizeBytes)|$($entry.QuickHash)"
        if (-not $quickBuckets.ContainsKey($quickKey)) { $quickBuckets[$quickKey] = [Collections.Generic.List[object]]::new() }
        $quickBuckets[$quickKey].Add($entry)
    }
    foreach ($quickBucket in $quickBuckets.Values) {
        if ($quickBucket.Count -gt 1) { $fullWork.AddRange($quickBucket) }
    }
    Invoke-DedupHashWork -Entries $fullWork.ToArray() -Cache $cache -Statistics $statistics -Drives $drives `
        -CloudRoots $cloudRoots -CancellationToken $CancellationToken
    $fullWork.AddRange($remoteWork)
    $groups = @(Get-DedupChecksumGroup -Entries $fullWork.ToArray() -KeepPolicy $KeepPolicy |
            Sort-Object -Stable -Property @{ Expression = { $_.RecoverableBytes }; Descending = $true }, 'Id')
    $CancellationToken.ThrowIfCancellationRequested()
    $statistics.DuplicateGroups = $groups.Count
    foreach ($group in $groups) { $statistics.RecoverableBytes += $group.RecoverableBytes }

    $scan = [pscustomobject]@{
        SchemaVersion = 3
        CreatedAtUtc = [DateTime]::UtcNow.ToString('O')
        DryRun = $true
        KeepPolicy = $KeepPolicy
        ProtectedPaths = @($ProtectedPaths)
        CloudRoots = $cloudRoots
        Groups = $groups
        Statistics = $statistics
        ReportPath = $null
    }
    if ($writeState -and $PSCmdlet.ShouldProcess($StateDirectory, 'Save the scan snapshot and hash cache')) {
        $CancellationToken.ThrowIfCancellationRequested()
        $scan.DryRun = $false
        Assert-DedupStateScope -StateDirectory $StateDirectory -CloudRoots $cloudRoots
        Save-DedupHashCache -StateDirectory $StateDirectory -Cache $cache -CloudRoots $cloudRoots
        Write-DedupJsonAtomic -Path ([System.IO.Path]::Combine($StateDirectory, 'last_scan_v3.json')) -Value $scan
    }
    if ($ExportReport) {
        $directory = Resolve-DedupOutputDirectory -OutputDir $OutputDir -CloudRoots $cloudRoots
        $reportPath = [IO.Path]::Combine($directory, "Dedup_Scan_$(Get-DedupTimestamp).$($ReportFormat.ToLowerInvariant())")
        if ($PSCmdlet.ShouldProcess($reportPath, 'Export the scan report')) {
            # Once state publication starts, allow all approved outputs to finish.
            if ($scan.DryRun) { $CancellationToken.ThrowIfCancellationRequested() }
            $scan.ReportPath = $reportPath
            if ($ReportFormat -eq 'Csv') {
                Write-DedupScanCsv -Path $reportPath -Groups $groups -CloudRoots $cloudRoots
            } else {
                Write-DedupJsonAtomic -Path $reportPath -Value $scan
            }
        }
    }
    return $scan
}
