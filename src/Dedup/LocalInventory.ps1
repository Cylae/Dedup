function Test-DedupStateEntry {
    param([string]$Path, [string]$StateDirectory)

    # Interrupted swaps can leave the sole original data under a sibling name.
    if ($Path -match '\.dedup_bak_[0-9a-f]{32}$|\\(?:_DedupMaster_Quarantine|\$RECYCLE\.BIN)(?:\\|$)') { return $true }
    if (!$StateDirectory) { return $false }
    # StateDirectory may also contain user data. Reserve only the journal tree,
    # operational files and their atomic write temporaries.
    $prefix = $StateDirectory.TrimEnd('\') + '\'
    return ($Path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and
        $Path.Substring($prefix.Length) -match '^(?:manifests(?:\\|$)|(?:config\.json|hash_cache\.json(?:\.lock)?|last_scan_v3\.json)(?:\.[0-9a-f]{32}\.tmp)?$)')
}

function Get-DedupLocalInventory {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()] [string[]] $Paths,
        [string[]] $CloudRoots = @(),
        [string] $StateDirectory,
        [long] $MinSizeBytes = 0,
        [switch] $IncludeEmpty,
        [string[]] $ExcludedExtensions = @(),
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    $blacklist = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $blacklist.UnionWith([string[]]@('$RECYCLE.BIN', 'System Volume Information', 'Windows', 'Program Files',
        'Program Files (x86)', 'ProgramData', 'AppData', 'Recovery', 'MSOCache', 'PerfLogs', 'Config.Msi',
        'Windows.old', 'OneDriveTemp', '$WinREAgent', '$SysReset', 'found.000', '_DedupMaster_Quarantine', '.git', 'node_modules'))
    $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $pending = [Collections.Generic.Stack[string]]::new()
    $options = [System.IO.EnumerationOptions]::new()
    $options.AttributesToSkip = 0
    $options.IgnoreInaccessible = $false
    foreach ($inputPath in $Paths) {
        $root = Resolve-DedupLocalSafePath -Path $inputPath -CloudRoots $CloudRoots
        if (-not $root) {
            Write-Verbose "Skipping unsafe or unavailable scan root $inputPath"
            continue
        }
        $tempInput = Test-DedupPathPrefix -Path $root -Prefix ([IO.Path]::GetTempPath())
        $excluded = $false
        foreach ($segment in $root.Split('\')) {
            if ($blacklist.Contains($segment) -and -not ($segment -eq 'AppData' -and $tempInput)) {
                $excluded = $true
                break
            }
        }
        if ($excluded) { Write-Verbose "Skipping excluded scan root $root"; continue }
        $pending.Push($root)
    }
    while ($pending.Count -gt 0) {
        $CancellationToken.ThrowIfCancellationRequested()
        $candidate = $pending.Pop()
        $enumerator = $null
        try {
            $path = Resolve-DedupLocalSafePath -Path $candidate -CloudRoots $CloudRoots
            if (-not $path -or -not $visited.Add($path)) { continue }
            if (Test-DedupStateEntry -Path $path -StateDirectory $StateDirectory) { continue }
            $metadata = [DedupMaster.Native.DedupNativeV3]::GetMetadata($path)
            if ([DedupMaster.Native.DedupNativeV3]::IsUnsafe($metadata.Attributes, $metadata.ReparseTag)) { continue }
            if ($metadata.Attributes -band [uint32][System.IO.FileAttributes]::Directory) {
                $longPath = [DedupMaster.Native.DedupNativeV3]::LongPath($path)
                $enumerator = [System.IO.Directory]::EnumerateFileSystemEntries($longPath, '*', $options).GetEnumerator()
                while ($enumerator.MoveNext()) {
                    $CancellationToken.ThrowIfCancellationRequested()
                    $child = $enumerator.Current
                    if (-not $blacklist.Contains([System.IO.Path]::GetFileName($child))) { $pending.Push($child) }
                }
                continue
            }
            if ($metadata.SizeBytes -lt $MinSizeBytes -or ($metadata.SizeBytes -eq 0 -and -not $IncludeEmpty)) { continue }
            if ([System.IO.Path]::GetExtension($path).ToLowerInvariant() -in $ExcludedExtensions) { continue }
            [pscustomobject]@{
                Source = 'Local'
                FullPath = $path
                SizeBytes = [long]$metadata.SizeBytes
                LastWriteTimeUtcTicks = [long]$metadata.LastWriteTimeUtcTicks
            }
        } catch [System.OperationCanceledException] {
            throw
        } catch {
            Write-Verbose "Skipping local entry '$candidate': $($_.Exception.Message)"
        } finally {
            if ($enumerator) { $enumerator.Dispose() }
        }
    }
}

function Get-DedupInodeGroup {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()] [object[]] $Entries,
        [string[]] $CloudRoots = @(),
        [string] $StateDirectory,
        [string[]] $ProtectedPaths = @(),
        [string[]] $ExcludedExtensions = @(),
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    $byInode = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($inputEntry in $Entries) {
        $CancellationToken.ThrowIfCancellationRequested()
        try {
            if (-not (Test-DedupLocalPath -Path $inputEntry.FullPath -CloudRoots $CloudRoots)) { continue }
            $identity = [DedupMaster.Native.DedupNativeV3]::GetIdentity($inputEntry.FullPath)
            if ($identity.SizeBytes -ne $inputEntry.SizeBytes -or $identity.LastWriteTimeUtcTicks -ne $inputEntry.LastWriteTimeUtcTicks) {
                continue
            }
            # The root scopes the serial to a volume even when cloned media shares a serial number.
            $volumeInode = "$($identity.VolumeRoot)|$($identity.InodeKey)"
            if (-not $byInode.ContainsKey($volumeInode)) {
                $byInode[$volumeInode] = [pscustomobject]@{
                    Identity = $identity
                    Paths = [Collections.Generic.List[string]]::new()
                }
            }
            $byInode[$volumeInode].Paths.Add($inputEntry.FullPath)
        } catch {
            Write-Verbose "Skipping local identity '$($inputEntry.FullPath)': $($_.Exception.Message)"
        }
    }
    foreach ($inode in $byInode.Values) {
        $CancellationToken.ThrowIfCancellationRequested()
        $paths = $inode.Paths.ToArray()
        [Array]::Sort($paths, [StringComparer]::OrdinalIgnoreCase)
        $identity = $inode.Identity
        $allPeers = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $allPeers.UnionWith($paths)
        $enumerationComplete = $true
        if ($identity.NumberOfLinks -gt 1) {
            $enumerationComplete = $false
            try {
                if (Test-DedupLocalPath -Path $paths[0] -CloudRoots $CloudRoots) {
                    $peerNames = [DedupMaster.Native.DedupNativeV3]::GetHardlinkPaths($paths[0])
                    foreach ($peerName in $peerNames) {
                        $peer = Normalize-DedupPath -Path $peerName -Source Local
                        $null = $allPeers.Add($peer)
                    }
                    $enumerationComplete = $allPeers.Count -eq $identity.NumberOfLinks -and $peerNames.Length -eq $identity.NumberOfLinks
                }
            } catch {
                Write-Verbose "Could not enumerate hardlinks for '$($paths[0])': $($_.Exception.Message)"
            }
        } else {
            $enumerationComplete = $identity.NumberOfLinks -eq 1 -and $paths.Length -eq 1
        }
        $peerPaths = [string[]]::new($allPeers.Count)
        $allPeers.CopyTo($peerPaths)
        [Array]::Sort($peerPaths, [StringComparer]::OrdinalIgnoreCase)
        $protected = -not $enumerationComplete
        $reserved = $false
        foreach ($peer in $peerPaths) {
            # An in-scope alias must not make an excluded cloud path readable.
            if ([IO.Path]::GetExtension($peer).ToLowerInvariant() -in $ExcludedExtensions -or
                (Test-DedupStateEntry -Path $peer -StateDirectory $StateDirectory) -or
                ($identity.NumberOfLinks -gt 1 -and !(Test-DedupLocalPath -Path $peer -CloudRoots $CloudRoots))) {
                $reserved = $true
                break
            }
            if (Test-DedupProtectedPath -Path $peer -Source Local -ProtectedPaths $ProtectedPaths) {
                $protected = $true
            }
        }
        if ($reserved) { continue }
        $modified = [DateTime]::new($identity.LastWriteTimeUtcTicks, [DateTimeKind]::Utc)
        [pscustomobject]@{
            Source = 'Local'
            FullPath = $paths[0]
            SizeBytes = [long]$identity.SizeBytes
            ModifiedUtc = $modified.ToString('O')
            LastWriteTimeUtcTicks = [long]$identity.LastWriteTimeUtcTicks
            ChangeTime = [long]$identity.ChangeTime
            MD5 = ''
            SHA256 = ''
            QuickHash = ''
            DriveId = ''
            InodeKey = $identity.InodeKey
            PeerPaths = $peerPaths
            InScopePeerPaths = $paths
            LinkCount = [int]$identity.NumberOfLinks
            IsProtected = $protected
            IsPeerGraphComplete = $enumerationComplete
            VolumeSerialNumber = $identity.VolumeSerialNumber
            FileSystem = $identity.FileSystem
            VolumeRoot = $identity.VolumeRoot
            Deleted = $false
        }
    }
}
