function Get-DedupQuarantineRoot {
    param([Parameter(Mandatory)][string]$VolumeRoot)
    return [IO.Path]::Combine($VolumeRoot, '_DedupMaster_Quarantine')
}

function Get-DedupQuarantinePath {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidatePattern('^[0-9A-Za-z_-]+$')][string]$SessionStamp,
        [string]$VolumeRoot
    )

    $normal = Normalize-DedupPath -Path $Path -Source Local
    if (-not $VolumeRoot) { $VolumeRoot = [DedupMaster.Native.DedupNativeV3]::GetVolumeRoot($normal) }
    $relative = [IO.Path]::GetRelativePath($VolumeRoot, $normal)
    if ($relative -eq '.' -or $relative -eq '..' -or $relative.StartsWith('..\') -or
        $relative -match '^_DedupMaster_Quarantine(?:\\|$)' -or [IO.Path]::IsPathRooted($relative)) {
        throw "SAFETY_ABORT: No safe quarantine path for '$normal'."
    }
    return [IO.Path]::Combine((Get-DedupQuarantineRoot $VolumeRoot), $SessionStamp, $relative)
}

function Enter-DedupMutation {
    $gate = [Threading.Mutex]::new($false, 'Global\DedupMasterProV3Actions')
    try {
        try { $held = $gate.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $held = $true }
        if (!$held) { throw 'SAFETY_ABORT: Another mutation batch is already running.' }
        return $gate
    }
    catch { $gate.Dispose(); throw }
}

function New-DedupSafeDirectory {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The action caller enforces the execution token and durable intent before working directory creation. Reports are explicit outputs.')]
    param([Parameter(Mandatory)][string]$Path, [string[]]$CloudRoots)

    if (-not (Test-DedupLocalPath -Path $Path -CloudRoots $CloudRoots -AllowMissing)) {
        throw "SAFETY_ABORT: Unsafe destination directory '$Path'."
    }
    [void][IO.Directory]::CreateDirectory([DedupMaster.Native.DedupNativeV3]::LongPath($Path))
    if (-not (Test-DedupLocalPath -Path $Path -CloudRoots $CloudRoots)) {
        throw "SAFETY_ABORT: Destination directory changed '$Path'."
    }
}

function Get-DedupRecycleFallback {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$VolumeRoot,
        [Parameter(Mandatory)][long]$SizeBytes,
        [long]$RecycleMaxBytes = 4GB
    )

    if ($SizeBytes -gt $RecycleMaxBytes) { return "File size exceeds the Recycle Bin threshold ($RecycleMaxBytes bytes)." }
    if ($Path.Length -ge 255) { return 'Full path has at least 255 characters.' }
    $driveType = [IO.DriveInfo]::new($VolumeRoot).DriveType
    if ($driveType -ne [IO.DriveType]::Fixed) { return "Volume type is $driveType (not Fixed)." }
}

function Invoke-DedupJournaledOperation {
    param(
        [Parameter(Mandatory)]$Wal,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Record,
        [Parameter(Mandatory)][scriptblock]$Operation
    )

    $Record.Phase = 'INTENT'
    $Record.TimestampUtc = [DateTime]::UtcNow.ToString('o')
    Add-DedupWalRecord -Path $Wal.Path -Record $Record
    try { & $Operation }
    catch {
        $Record.Phase = if ($_.Exception.Message -match 'SAFETY_ABORT') { 'ABORTED' } else { 'FAILED' }
        $Record.TimestampUtc = [DateTime]::UtcNow.ToString('o')
        $Record.Error = $_.Exception.Message
        Add-DedupWalRecord -Path $Wal.Path -Record $Record
        throw
    }
    $Record.Phase = 'COMMITTED'
    $Record.TimestampUtc = [DateTime]::UtcNow.ToString('o')
    Add-DedupWalRecord -Path $Wal.Path -Record $Record
}

function Test-DedupOccupiedPath {
    param([Parameter(Mandatory)][string]$Path)

    try {
        [void][IO.File]::GetAttributes([DedupMaster.Native.DedupNativeV3]::LongPath($Path))
        return $true
    }
    catch [IO.FileNotFoundException] { return $false }
    catch [IO.DirectoryNotFoundException] { return $false }
}

function Get-DedupQuarantineManifest {
    param([string]$StateDirectory = (Get-DedupStateDirectory), [string[]]$CloudRoots)

    $directory = Join-Path (Get-DedupStateDirectory $StateDirectory) 'manifests'
    if ((Test-DedupLocalPath -Path $directory -CloudRoots $CloudRoots) -and [IO.Directory]::Exists($directory)) {
        Get-ChildItem -LiteralPath $directory -File -Filter 'manifest_*.jsonl' |
            Sort-Object Name -Descending | Select-Object Name, FullName, LastWriteTimeUtc, Length
    }
}

function Restore-DedupQuarantine {
    <#
    .SYNOPSIS
    List recovery journals or restore verified quarantine entries.
    .DESCRIPTION
    With a manifest path, preview verifies bytes and reports destination collisions.
    Live restoration requires the exact RESTORE token. OperationId limits restoration to selected entries.
    RestorePath takes a single operation ID and restores a staged local file to a vacant path on the same volume.
    .EXAMPLE
    Restore-DedupQuarantine -List
    .EXAMPLE
    Restore-DedupQuarantine -ManifestPath 'C:\Recovery\manifest_example.jsonl' -Live -ExecutionToken RESTORE
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$ManifestPath,
        [guid[]]$OperationId,
        [string]$StateDirectory,
        [string[]]$CustomCloudExclusions,
        [switch]$List,
        [switch]$Live,
        [string]$ExecutionToken,
        [ValidateNotNullOrEmpty()][string]$RestorePath
    )

    $alternate = $PSBoundParameters.ContainsKey('RestorePath')
    if ($alternate -and ($List -or !$ManifestPath -or !$OperationId -or $OperationId.Count -ne 1 -or $OperationId[0] -eq [guid]::Empty)) {
        throw 'RestorePath requires a manifest and one nonempty OperationId.'
    }
    $config = Get-DedupConfig -StateDirectory $StateDirectory -CustomCloudExclusions $CustomCloudExclusions
    $CustomCloudExclusions = @($config.CustomCloudExclusions) + @($CustomCloudExclusions | Where-Object { $_ })
    $cloudRoots = @(Get-DedupCloudRoots -CustomCloudExclusions $CustomCloudExclusions)
    Assert-DedupStateScope -StateDirectory $StateDirectory -CloudRoots $cloudRoots
    if ($List -or -not $ManifestPath) { return Get-DedupQuarantineManifest -StateDirectory $StateDirectory -CloudRoots $cloudRoots }
    $execute = !$WhatIfPreference -and (Confirm-DedupExecution -Live:$Live -ExecutionToken $ExecutionToken -RequiredToken RESTORE)
    $ManifestPath = Resolve-DedupLocalSafePath -Path $ManifestPath -CloudRoots $cloudRoots
    if (-not $ManifestPath) { throw 'SAFETY_ABORT: The recovery manifest is missing or unsafe.' }
    if ($execute) {
        $confirmationTarget = if ($alternate) { $RestorePath } else { $ManifestPath }
        $execute = $PSCmdlet.ShouldProcess($confirmationTarget, 'Restore verified quarantine entries')
    }
    $gate = if ($execute) { Enter-DedupMutation }
    try {
    $records = @(Read-DedupWal -Path $ManifestPath)
    $wal = if ($execute) { New-DedupWal -StateDirectory $StateDirectory }
    $latest = Get-DedupWalPhase -Records $records
    $intents = @($records | Where-Object {
        $_.Phase -eq 'INTENT' -and $_.Action -in @('QuarantineLocal', 'MigrateFolder', 'PurgeDriveFsCache', 'HardlinkLocal') -and
        (-not $OperationId -or [guid]$_.OperationId -in $OperationId)
    })
    if ($alternate -and ($intents.Count -ne 1 -or $intents[0].Action -notin 'QuarantineLocal','HardlinkLocal' -or
            ($intents[0].Action -eq 'HardlinkLocal' -and $latest[$intents[0].OperationId] -eq 'COMMITTED'))) {
        throw 'RestorePath requires an operation for a quarantined local file or an interrupted hardlink replacement.'
    }
    [array]::Reverse($intents)
    foreach ($intent in $intents) {
        $status = 'Ready'
        $reason = $null
        $source = [string]$intent.SourcePath
        $destination = if ($alternate) { $RestorePath } else { $source }
        $isHardlink = $intent.Action -eq 'HardlinkLocal'
        $phase = $latest[$intent.OperationId]
        if ($isHardlink -and $phase -eq 'COMMITTED') { continue }
        $quarantine = if ($isHardlink) { [string]$intent.BackupPath } else { [string]$intent.QuarantinePath }
        $isDirectory = $intent.Action -in @('MigrateFolder', 'PurgeDriveFsCache')
        try {
            if ($phase -in 'FAILED','ABORTED') {
                throw "The recorded operation ended in $phase. Inspect any retained backup manually."
            }
            if (![IO.Path]::IsPathFullyQualified($source) -or ![IO.Path]::IsPathFullyQualified($quarantine) -or
                (Normalize-DedupPath $source) -cne $source -or (Normalize-DedupPath $quarantine) -cne $quarantine) {
                throw 'Expected absolute, normalized journal paths.'
            }
            # An alternate restore only uses the original path to verify the journal layout.
            if ($alternate -and $source) { $source = Normalize-DedupPath -Path $source }
            if (-not $source -or -not $quarantine -or
                (!$alternate -and -not (Test-DedupLocalPath -Path $source -CloudRoots $cloudRoots -AllowMissing)) -or
                -not (Test-DedupLocalPath -Path $quarantine -CloudRoots $cloudRoots -AllowMissing)) {
                throw 'Unsafe original or quarantine path.'
            }
            if ($alternate) {
                $destination = Resolve-DedupLocalSafePath -Path $RestorePath -CloudRoots $cloudRoots -AllowMissing
                $volume = [IO.Path]::GetPathRoot($quarantine)
                if (!$destination -or [IO.Path]::GetPathRoot($destination) -ne $volume -or
                    (Test-DedupPathPrefix -Path $destination -Prefix (Get-DedupQuarantineRoot $volume))) {
                    throw 'RestorePath must be a safe path on the same volume outside quarantine.'
                }
            }
            if (-not (Test-DedupOccupiedPath -Path $quarantine)) {
                $status = 'Unavailable'
                $reason = 'The quarantine entry is absent.'
            }
            elseif (Test-DedupOccupiedPath -Path $destination) {
                $status = 'Collision'
                $reason = if ($alternate) { 'The destination path already exists.' } else { 'The original path already exists.' }
            }
            else {
                if ($isHardlink) {
                    $leaf = [regex]::Escape([IO.Path]::GetFileName($source))
                    if ([IO.Path]::GetDirectoryName($source) -ne [IO.Path]::GetDirectoryName($quarantine) -or
                        [IO.Path]::GetFileName($quarantine) -notmatch "^(?:$leaf)?\.dedup_bak_[0-9a-f]{32}$") {
                        throw 'The journal path does not match the sibling hardlink backup layout.'
                    }
                }
                else {
                    $root = [DedupMaster.Native.DedupNativeV3]::GetVolumeRoot($quarantine)
                    $relative = [IO.Path]::GetRelativePath((Get-DedupQuarantineRoot $root), $quarantine)
                    $parts = $relative.Split('\', 2)
                    if ($parts.Length -ne 2 -or $parts[0] -notmatch '^[0-9A-Za-z_-]+$' -or
                        (Get-DedupQuarantinePath -Path $source -SessionStamp $parts[0] -VolumeRoot $root) -ne $quarantine) {
                        throw 'The journal path does not match the same-volume quarantine layout.'
                    }
                }
                if ($isDirectory) {
                    $directoryInode = [DedupMaster.Native.DedupNativeV3]::GetDirectoryInodeKey($quarantine)
                    $journalInode = $intent.PSObject.Properties['InodeKey']
                    if ($journalInode -and $journalInode.Value -and $directoryInode -ne $journalInode.Value) {
                        throw 'Quarantined directory inode differs from the journal.'
                    }
                    $migration = $intent.Action -eq 'MigrateFolder'
                    $tree = Get-DedupTreeEvidence -Path $quarantine -CloudRoots $cloudRoots -AllowJunctions:$migration -RejectNamedStreams
                    if ($tree.Digest -ne $intent.TreeSha256) { throw 'Quarantined directory checksum differs from the journal.' }
                }
                else {
                    $hash = [DedupMaster.Native.DedupNativeV3]::HashFile($quarantine, $false)
                    $journalInode = $intent.PSObject.Properties['InodeKey']
                    if ($hash.SHA256 -ne $intent.SHA256 -or $hash.Identity.SizeBytes -ne $intent.SizeBytes -or
                        ($journalInode -and $journalInode.Value -and $hash.Identity.InodeKey -ne $journalInode.Value)) {
                        throw 'Quarantined file checksum, length or inode differs from the journal.'
                    }
                }
                if ($execute) {
                    $restore = [ordered]@{
                        OperationId = [guid]::NewGuid().ToString()
                        OriginalOperationId = $intent.OperationId
                        OriginalManifest = $ManifestPath
                        Action = 'RestoreQuarantine'
                        SourcePath = $quarantine
                        TargetPath = $destination
                        QuarantinePath = $quarantine
                        SizeBytes = $intent.SizeBytes
                        SHA256 = if ($isDirectory) { $intent.TreeSha256 } else { $intent.SHA256 }
                    }
                    if ($alternate) { $restore.OriginalPath = $source }
                    Invoke-DedupJournaledOperation -Wal $wal -Record $restore -Operation {
                        New-DedupSafeDirectory -Path ([IO.Path]::GetDirectoryName($destination)) -CloudRoots $cloudRoots
                        if (-not (Test-DedupLocalPath -Path $destination -CloudRoots $cloudRoots -AllowMissing) -or
                            (Test-DedupOccupiedPath -Path $destination)) {
                            throw 'SAFETY_ABORT: The destination path changed before restoration.'
                        }
                        if ($isDirectory) {
                            if ($intent.Action -eq 'PurgeDriveFsCache' -and (Test-DedupDriveFsRunning)) {
                                throw 'SAFETY_ABORT: Exit Google Drive for desktop before restoring its cache.'
                            }
                            [DedupMaster.Native.DedupNativeV3]::MoveDirectory($quarantine, $source, $directoryInode)
                            try {
                                $restored = Get-DedupTreeEvidence -Path $source -CloudRoots $cloudRoots -AllowJunctions:$migration -RejectNamedStreams
                                if ($restored.Digest -ne $intent.TreeSha256) { throw 'Restored directory differs from the journal.' }
                            }
                            catch {
                                $failure = $_.Exception.Message
                                try { [DedupMaster.Native.DedupNativeV3]::MoveDirectory($source, $quarantine, $directoryInode) }
                                catch { throw "SAFETY_ABORT_DRIFT: $failure Rollback failed. $($_.Exception.Message)" }
                                throw "SAFETY_ABORT_DRIFT: $failure The directory was returned to quarantine."
                            }
                        }
                        else {
                            [DedupMaster.Native.DedupNativeV3]::MoveVerifiedFile($quarantine, $destination, $intent.SHA256, $hash.Identity.InodeKey)
                        }
                    }
                    $status = 'Restored'
                }
            }
        }
        catch {
            $status = 'Rejected'
            $reason = $_.Exception.Message
        }
        $result = [ordered]@{
            OperationId = $intent.OperationId
            OriginalPhase = $latest[$intent.OperationId]
            SourcePath = $source
            QuarantinePath = $quarantine
            Status = $status
            Reason = $reason
            WalPath = if ($wal) { $wal.Path }
        }
        if ($alternate) { $result.DestinationPath = $destination }
        [pscustomobject]$result
    }
    } finally {
        if ($gate) { $gate.ReleaseMutex(); $gate.Dispose() }
    }
}

function Invoke-DedupRecycleStagedFile {
    param(
        [Parameter(Mandatory)]$Wal,
        [Parameter(Mandatory)][Collections.IDictionary]$QuarantineRecord,
        [Parameter(Mandatory)]$Survivor,
        [Parameter(Mandatory)]$Target,
        [Parameter(Mandatory)][string]$Algorithm,
        [string[]]$CloudRoots,
        [Parameter(Mandatory)]$Memo
    )

    $staged = $QuarantineRecord.QuarantinePath
    $evidence = @{ Entry = $Survivor; Algorithm = $Algorithm }
    $localLease = @{ CloudRoots = $CloudRoots; Memo = $Memo }
    $record = [ordered]@{
        OperationId = [guid]::NewGuid().ToString()
        OriginalOperationId = $QuarantineRecord.OperationId
        Action = 'RecycleLocal'
        SourcePath = $staged
        TargetPath = $staged
        OriginalPath = $QuarantineRecord.SourcePath
        SurvivorPath = $Survivor.FullPath
        QuarantinePath = $staged
        SHA256 = $Target.SHA256
        MD5 = $Target.MD5
        SizeBytes = $Target.SizeBytes
        InodeKey = $Target.InodeKey
    }
    try {
        Invoke-DedupJournaledOperation -Wal $Wal -Record $record -Operation {
            if ($Survivor.Source -eq 'Drive') {
                Assert-DedupRemoteEvidence @evidence -CloudRoots $CloudRoots
            } else {
                [void](Open-DedupLocalEvidence @evidence @localLease)
            }
            if (!(Test-DedupLocalPath -Path $staged -CloudRoots $CloudRoots)) {
                throw 'SAFETY_ABORT_DRIFT: Staged recycle path is missing or unsafe.'
            }
            [DedupMaster.Native.DedupRecycleBin]::RecycleStagedPath(
                $staged, $Target.SHA256, $Target.InodeKey, $Target.LastWriteTimeUtcTicks
            )
        }
        return [pscustomobject]$record
    }
    catch {
        # A Shell refusal can leave a verified file safely staged. A drift or WAL
        # failure invalidates the batch and must reach the caller immediately.
        if ($record.Phase -ne 'FAILED' -or $_.Exception.Message -match 'SAFETY_ABORT' -or
            -not (Test-DedupOccupiedPath -Path $staged)) { throw }
        return [pscustomobject]$record
    }
}
