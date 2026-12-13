function Get-DedupTreeEvidence {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string[]]$CloudRoots,
        [string[]]$ProtectedPaths,
        [switch]$RequireIndependentFiles,
        [switch]$AllowJunctions,
        [switch]$RejectNamedStreams,
        [ValidateRange(1, 8)][int]$HashWorkers = 1
    )

    $root = Normalize-DedupPath -Path $Path -Source Local
    if (-not (Test-DedupLocalPath -Path $root -CloudRoots $CloudRoots) -or
        -not [IO.Directory]::Exists([DedupMaster.Native.DedupNativeV3]::LongPath($root))) {
        throw "SAFETY_ABORT: Unsafe or unavailable directory '$root'."
    }
    if ($RejectNamedStreams -and [DedupMaster.Native.DedupNativeV3]::HasNamedStreams($root)) {
        throw "SAFETY_ABORT: Migration cannot verify named data streams for '$root'."
    }
    $directories = [Collections.Generic.List[string]]::new()
    $paths = [Collections.Generic.List[string]]::new()
    $junctions = [Collections.Generic.List[object]]::new()
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($root)
    while ($pending.Count) {
        $directory = $pending.Pop()
        if (-not (Test-DedupLocalPath -Path $directory -CloudRoots $CloudRoots)) {
            throw "SAFETY_ABORT_DRIFT: Directory changed while enumerating '$directory'."
        }
        foreach ($child in [IO.Directory]::EnumerateFileSystemEntries([DedupMaster.Native.DedupNativeV3]::LongPath($directory))) {
            $normal = Normalize-DedupPath -Path $child -Source Local
            foreach ($cloudRoot in $CloudRoots) {
                if (Test-DedupPathPrefix -Path $normal -Prefix $cloudRoot -Source Local) {
                    throw "SAFETY_ABORT: Tree intersects excluded cloud path '$normal'."
                }
            }
            $relative = [IO.Path]::GetRelativePath($root, $normal)
            $metadata = [DedupMaster.Native.DedupNativeV3]::GetMetadata($normal)
            $isDirectory = ($metadata.Attributes -band [IO.FileAttributes]::Directory) -ne 0
            if ([DedupMaster.Native.DedupNativeV3]::IsUnsafe($metadata.Attributes, $metadata.ReparseTag)) {
                if ($AllowJunctions -and $isDirectory -and $metadata.ReparseTag -eq [uint32]2684354563) {
                    $target = [IO.DirectoryInfo]::new($child).LinkTarget
                    if (-not $target) { throw "SAFETY_ABORT: Cannot identify junction '$normal'." }
                    $junctions.Add([pscustomobject]@{ RelativePath = $relative; LinkTarget = $target })
                    continue
                }
                throw "SAFETY_ABORT: The tree contains an unsafe entry '$normal'."
            }
            if ($isDirectory) {
                if ($RejectNamedStreams -and [DedupMaster.Native.DedupNativeV3]::HasNamedStreams($normal)) {
                    throw "SAFETY_ABORT: Migration cannot verify named data streams for '$normal'."
                }
                $directories.Add($relative)
                $pending.Push($normal)
            }
            else {
                if (-not (Test-DedupLocalPath -Path $normal -CloudRoots $CloudRoots)) {
                    throw "SAFETY_ABORT: File is on an excluded or unsafe path '$normal'."
                }
                if ($RejectNamedStreams -and [DedupMaster.Native.DedupNativeV3]::HasNamedStreams($normal)) {
                    throw "SAFETY_ABORT: Migration cannot verify named data streams for '$normal'."
                }
                $paths.Add($normal)
            }
        }
    }

    $directories.Sort([StringComparer]::Ordinal)
    $paths.Sort([StringComparer]::Ordinal)
    $entries = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    if ($HashWorkers -eq 1) {
        foreach ($file in $paths) {
            $entries.Add($file, [DedupMaster.Native.DedupNativeV3]::HashFile($file, $false))
        }
    }
    else {
        $paths | ForEach-Object -Parallel {
            $file = $_
            try { [pscustomobject]@{ Path = $file; Evidence = [DedupMaster.Native.DedupNativeV3]::HashFile($file, $false); ErrorMessage = $null } }
            catch { [pscustomobject]@{ Path = $file; Evidence = $null; ErrorMessage = $_.Exception.Message } }
        } -ThrottleLimit $HashWorkers | ForEach-Object {
            if ($_.ErrorMessage) { throw "SAFETY_ABORT_DRIFT: Cannot hash '$($_.Path)'. $($_.ErrorMessage)" }
            $entries.Add($_.Path, $_.Evidence)
        }
    }
    $files = [Collections.Generic.List[object]]::new()
    $size = 0L
    foreach ($file in $paths) {
        $hash = $entries[$file]
        if ($hash.Identity.NumberOfLinks -gt 1) {
            # A matching hash is not an independent migration copy when both
            # names point at the same inode. Robocopy creates one file per path.
            if ($RequireIndependentFiles) {
                throw "SAFETY_ABORT_DRIFT: Migration destination contains a shared inode at '$file'."
            }
            $peers = [DedupMaster.Native.DedupNativeV3]::GetHardlinkPaths($file)
            if ($peers.Length -ne $hash.Identity.NumberOfLinks -or
                [DedupMaster.Native.DedupNativeV3]::GetIdentity($file).InodeKey -ne $hash.Identity.InodeKey) {
                throw "SAFETY_ABORT_DRIFT: Hardlink graph changed for '$file'."
            }
            foreach ($peer in $peers) {
                if (Test-DedupProtectedPath -Path $peer -Source Local -ProtectedPaths $ProtectedPaths) {
                    throw "SAFETY_ABORT: Tree contains a hardlink to protected path '$peer'."
                }
                foreach ($excluded in $CloudRoots) {
                    if (Test-DedupPathPrefix -Path $peer -Prefix $excluded -Source Local) {
                        throw "SAFETY_ABORT: Tree contains a hardlink to excluded cloud path '$peer'."
                    }
                }
            }
        }
        $size += $hash.Identity.SizeBytes
        $files.Add([pscustomobject]@{
            RelativePath = [IO.Path]::GetRelativePath($root, $file)
            SizeBytes = $hash.Identity.SizeBytes
            SHA256 = $hash.SHA256
        })
    }
    $result = [pscustomobject]@{
        Files = $files.ToArray()
        Directories = $directories.ToArray()
        Junctions = @($junctions | Sort-Object -CaseSensitive -Culture 'en-US' -Property RelativePath)
        SizeBytes = $size
        Digest = $null
        CopyDigest = $null
    }
    $copy = [ordered]@{ Files = $result.Files; Directories = $result.Directories }
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $bytes = $utf8.GetBytes((ConvertTo-Json -InputObject $copy -Depth 10 -Compress))
    $result.CopyDigest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
    $copy.Junctions = $result.Junctions
    $bytes = $utf8.GetBytes((ConvertTo-Json -InputObject $copy -Depth 10 -Compress))
    $result.Digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
    return $result
}

function Assert-DedupMigrationCopy {
    param([Parameter(Mandatory)]$Expected, [Parameter(Mandatory)]$Actual)

    if ($Expected.CopyDigest -ne $Actual.CopyDigest -or $Actual.Junctions.Count) {
        throw 'SAFETY_ABORT_DRIFT: Destination file hashes or tree layout differ from the source.'
    }
}

function Get-DedupMigrationWorkerCount {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Topology)

    $letter = [IO.Path]::GetPathRoot($Path).Substring(0, 1)
    foreach ($drive in $Topology.Drives) {
        if ($drive.DriveLetter -eq $letter -and ($drive.MediaType -eq 'SSD' -or $drive.BusType -eq 'NVMe')) { return 4 }
    }
    return 1
}

function Invoke-DedupRobocopy {
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination)

    $robocopy = [IO.Path]::Combine([Environment]::SystemDirectory, 'robocopy.exe')
    $PSNativeCommandUseErrorActionPreference = $false
    $arguments = @($Source, $Destination, '/E', '/XJ', '/SL', '/COPY:DAT', '/DCOPY:T', '/R:2', '/W:2', '/MT:8',
        '/XA:O', '/XC', '/XN', '/XO', '/NFL', '/NDL', '/NP')
    $messages = @(& $robocopy @arguments 2>&1 | Select-Object -Last 32)
    if ($LASTEXITCODE -lt 0 -or $LASTEXITCODE -ge 8) { throw "Robocopy exited with code $LASTEXITCODE. $($messages -join [Environment]::NewLine)" }
    return $LASTEXITCODE
}

function Invoke-SafeFolderMigration {
    <#
    .SYNOPSIS
    Verify a Robocopy migration before quarantining the original folder.
    .DESCRIPTION
    Preview is the default. Live migration requires the exact MIGRATE token and a new destination.
    The operation preserves the original tree in its source volume quarantine and writes a recovery journal.
    Directory junctions remain in the original tree and are excluded from the copy.
    .EXAMPLE
    Invoke-SafeFolderMigration -SourcePath 'C:\Archive' -DestinationPath 'D:\Archive'
    .EXAMPLE
    Invoke-SafeFolderMigration -SourcePath 'C:\Archive' -DestinationPath 'D:\Archive' -Live -ExecutionToken MIGRATE
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][Alias('Source')][string]$SourcePath,
        [Parameter(Mandatory)][Alias('Destination')][string]$DestinationPath,
        [string[]]$ProtectedPaths,
        [string[]]$CustomCloudExclusions,
        [string]$StateDirectory,
        [ValidateSet('Quarantine', 'SameDriveQuarantine', 'RecycleBin')][string]$LocalDeleteMode = 'Quarantine',
        [switch]$Live,
        [string]$ExecutionToken
    )

    $execute = !$WhatIfPreference -and (Confirm-DedupExecution -Live:$Live -ExecutionToken $ExecutionToken -RequiredToken MIGRATE)
    $config = Get-DedupConfig -StateDirectory $StateDirectory -CustomCloudExclusions $CustomCloudExclusions
    $exclusions = @(@($config.CustomCloudExclusions; $CustomCloudExclusions) | Where-Object { $_ })
    $cloudRoots = @(Get-DedupCloudRoots -CustomCloudExclusions $exclusions)
    Assert-DedupStateScope -StateDirectory $StateDirectory -CloudRoots $cloudRoots
    $StateDirectory = Get-DedupStateDirectory -StateDirectory $StateDirectory -CloudRoots $cloudRoots
    $source = Resolve-DedupLocalSafePath -Path $SourcePath -CloudRoots $cloudRoots
    $destination = Resolve-DedupLocalSafePath -Path $DestinationPath -CloudRoots $cloudRoots -AllowMissing
    if (-not $source -or -not $destination -or
        (Test-DedupPathPrefix -Path $destination -Prefix $source -Source Local) -or
        (Test-DedupPathPrefix -Path $source -Prefix $destination -Source Local) -or
        $source -eq [IO.Path]::GetPathRoot($source) -or
        (Test-DedupOccupiedPath -Path $destination)) {
        throw 'SAFETY_ABORT: Migration requires a safe non-root source and a new destination outside source ancestry.'
    }
    if ((Test-DedupPathPrefix -Path $StateDirectory -Prefix $source) -or
        (Test-DedupPathPrefix -Path $StateDirectory -Prefix $destination)) {
        throw 'SAFETY_ABORT: Keep the recovery journal outside both migration trees.'
    }
    foreach ($excluded in $cloudRoots) {
        if (Test-DedupPathPrefix -Path $excluded -Prefix $destination) {
            throw "SAFETY_ABORT: Migration destination contains excluded cloud path '$excluded'."
        }
    }
    $prefixes = @(Resolve-DedupProtectedPath -ProtectedPaths @($config.ProtectedPaths; $ProtectedPaths) -CloudRoots $cloudRoots)
    foreach ($prefix in $prefixes) {
        if ($prefix -notmatch '^[A-Za-z]:[\\/]|^\\\\') { continue }
        if ((Test-DedupPathPrefix -Path $source -Prefix $prefix -Source Local) -or
            (Test-DedupPathPrefix -Path $prefix -Prefix $source -Source Local)) {
            throw "SAFETY_ABORT: Migration source intersects protected path '$prefix'."
        }
        if ((Test-DedupPathPrefix -Path $destination -Prefix $prefix -Source Local) -or
            (Test-DedupPathPrefix -Path $prefix -Prefix $destination -Source Local)) {
            throw "SAFETY_ABORT: Migration destination intersects protected path '$prefix'."
        }
    }
    $topology = Get-DedupStorageTopology -CloudRoots $cloudRoots
    $sourceWorkers = Get-DedupMigrationWorkerCount -Path $source -Topology $topology
    $destinationWorkers = Get-DedupMigrationWorkerCount -Path $destination -Topology $topology
    $sourceInode = [DedupMaster.Native.DedupNativeV3]::GetDirectoryInodeKey($source)
    $sourceOptions = @{
        CloudRoots = $cloudRoots
        ProtectedPaths = $prefixes
        HashWorkers = $sourceWorkers
        AllowJunctions = $true
        RejectNamedStreams = $true
    }
    $destinationOptions = @{
        CloudRoots = $cloudRoots
        HashWorkers = $destinationWorkers
        RequireIndependentFiles = $true
        RejectNamedStreams = $true
    }
    $sourceTree = Get-DedupTreeEvidence -Path $source @sourceOptions
    $driveRoot = [IO.Path]::GetPathRoot($destination)
    $free = [IO.DriveInfo]::new($driveRoot).AvailableFreeSpace
    if ($free -lt $sourceTree.SizeBytes + 100MB) {
        throw "SAFETY_ABORT: Destination needs $($sourceTree.SizeBytes + 100MB) bytes of available space."
    }
    if ($execute) { $execute = $PSCmdlet.ShouldProcess($destination, "Copy '$source' and quarantine the verified original") }
    $result = [pscustomobject]@{
        SourcePath = $source
        DestinationPath = $destination
        SizeBytes = $sourceTree.SizeBytes
        FileCount = $sourceTree.Files.Count
        ExcludedJunctions = @($sourceTree.Junctions | ForEach-Object RelativePath)
        DryRun = -not $execute
        QuarantinePath = $null
        WalPath = $null
        RobocopyExitCode = $null
        FallbackReason = $null
    }
    if (-not $execute) { return $result }

    $gate = Enter-DedupMutation
    $wal = $null
    try {
    $wal = New-DedupWal -StateDirectory $StateDirectory
    $result.WalPath = $wal.Path
    $quarantine = Get-DedupQuarantinePath -Path $source -SessionStamp $wal.SessionStamp
    if (-not (Test-DedupLocalPath -Path $quarantine -CloudRoots $cloudRoots -AllowMissing) -or
        (Test-DedupProtectedPath -Path $quarantine -Source Local -ProtectedPaths $prefixes) -or
        (Test-DedupOccupiedPath -Path $quarantine)) {
        throw 'SAFETY_ABORT: Migration quarantine path is unsafe or occupied.'
    }
    $copy = [ordered]@{
        OperationId = [guid]::NewGuid().ToString()
        Action = 'MigrateCopy'
        SourcePath = $source
        TargetPath = $destination
        SizeBytes = $sourceTree.SizeBytes
        TreeSha256 = $sourceTree.CopyDigest
    }
    Invoke-DedupJournaledOperation -Wal $wal -Record $copy -Operation {
        if ((Test-DedupOccupiedPath -Path $destination) -or
            -not (Test-DedupLocalPath -Path $destination -CloudRoots $cloudRoots -AllowMissing)) {
            throw 'SAFETY_ABORT_DRIFT: Migration destination was occupied or changed.'
        }
        New-DedupSafeDirectory -Path ([IO.Path]::GetDirectoryName($destination)) -CloudRoots $cloudRoots
        $sourceLease = [DedupMaster.Native.DedupNativeV3]::OpenVerifiedDirectory($source, $sourceInode)
        try {
            $destinationLease = [DedupMaster.Native.DedupNativeV3]::CreateNewDirectory($destination)
            try {
                $copy['DestinationInodeKey'] = $destinationLease.InodeKey
                $result.RobocopyExitCode = Invoke-DedupRobocopy -Source $source -Destination $destination
                $destinationTree = Get-DedupTreeEvidence -Path $destination @destinationOptions
                Assert-DedupMigrationCopy -Expected $sourceTree -Actual $destinationTree
            }
            finally { $destinationLease.Dispose() }
        }
        finally { $sourceLease.Dispose() }
    }
    $destinationInode = $copy['DestinationInodeKey']
    $result.QuarantinePath = $quarantine
    if ($LocalDeleteMode -eq 'RecycleBin') {
        $root = [DedupMaster.Native.DedupNativeV3]::GetVolumeRoot($source)
        $result.FallbackReason = Get-DedupRecycleFallback -Path $source -VolumeRoot $root -SizeBytes $sourceTree.SizeBytes
        if (-not $result.FallbackReason) { $result.FallbackReason = 'The migration source is retained in the reversible folder journal.' }
    }
    $move = [ordered]@{
        OperationId = [guid]::NewGuid().ToString()
        Action = 'MigrateFolder'
        SourcePath = $source
        TargetPath = $destination
        QuarantinePath = $quarantine
        SizeBytes = $sourceTree.SizeBytes
        TreeSha256 = $sourceTree.Digest
        InodeKey = $sourceInode
        FallbackReason = $result.FallbackReason
    }
    Invoke-DedupJournaledOperation -Wal $wal -Record $move -Operation {
        $destinationLease = [DedupMaster.Native.DedupNativeV3]::OpenVerifiedDirectory($destination, $destinationInode)
        try {
        $fresh = Get-DedupTreeEvidence -Path $source @sourceOptions
        if ($fresh.Digest -ne $sourceTree.Digest) { throw 'SAFETY_ABORT_DRIFT: Source content changed during migration.' }
        $destinationTree = Get-DedupTreeEvidence -Path $destination @destinationOptions
        Assert-DedupMigrationCopy -Expected $fresh -Actual $destinationTree
        New-DedupSafeDirectory -Path ([IO.Path]::GetDirectoryName($quarantine)) -CloudRoots $cloudRoots
        [DedupMaster.Native.DedupNativeV3]::MoveDirectory($source, $quarantine, $sourceInode)
        try {
            $moved = Get-DedupTreeEvidence -Path $quarantine @sourceOptions
            if ($moved.Digest -ne $sourceTree.Digest) { throw 'Quarantined source tree changed during the move.' }
            $destinationTree = Get-DedupTreeEvidence -Path $destination @destinationOptions
            Assert-DedupMigrationCopy -Expected $moved -Actual $destinationTree
        }
        catch {
            $failure = $_.Exception.Message
            try { [DedupMaster.Native.DedupNativeV3]::MoveDirectory($quarantine, $source, $sourceInode) }
            catch { throw "SAFETY_ABORT_DRIFT: $failure Source is retained at '$quarantine'. Rollback failed. $($_.Exception.Message)" }
            throw "SAFETY_ABORT_DRIFT: $failure Source was restored to '$source'."
        }
        } finally { $destinationLease.Dispose() }
    }
    return $result
    } catch {
        if ($wal -and [IO.File]::Exists([DedupMaster.Native.DedupNativeV3]::LongPath($wal.Path))) {
            $failure = [InvalidOperationException]::new("$($_.Exception.Message) Recovery journal: $($wal.Path)", $_.Exception)
            $failure.Data['DedupWalPath'] = $wal.Path
            throw $failure
        }
        throw
    } finally { $gate.ReleaseMutex(); $gate.Dispose() }
}
