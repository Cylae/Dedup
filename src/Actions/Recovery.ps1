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
    Live restoration requires the exact RESTORE token. Omit OperationId to consider the entire manifest.
    An explicit selection must contain distinct, nonempty operation IDs from this manifest's restore preview.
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
    $selective = $PSBoundParameters.ContainsKey('OperationId')
    $selection = [Collections.Generic.HashSet[guid]]::new()
    if ($selective) {
        if ($List -or !$ManifestPath -or !$OperationId) {
            throw 'SAFETY_ABORT: OperationId requires a manifest and a nonempty selection.'
        }
        foreach ($id in $OperationId) {
            if ($id -eq [guid]::Empty -or !$selection.Add($id)) {
                throw 'SAFETY_ABORT: OperationId values must be nonempty and unique.'
            }
        }
    }
    $config = Get-DedupConfig -StateDirectory $StateDirectory -CustomCloudExclusions $CustomCloudExclusions
    $CustomCloudExclusions = @($config.CustomCloudExclusions) + @($CustomCloudExclusions | Where-Object { $_ })
    $cloudRoots = @(Get-DedupCloudRoots -CustomCloudExclusions $CustomCloudExclusions)
    $StateDirectory = Get-DedupStateDirectory -StateDirectory $StateDirectory -CloudRoots $cloudRoots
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
            !($_.Action -eq 'HardlinkLocal' -and $latest[$_.OperationId] -eq 'COMMITTED') -and
            (!$selective -or $selection.Contains([guid]$_.OperationId))
        })
        if ($selective -and $intents.Count -ne $selection.Count) {
            throw 'SAFETY_ABORT: Every OperationId must appear in this manifest''s restore preview.'
        }
        if ($alternate -and $intents[0].Action -notin 'QuarantineLocal','HardlinkLocal') {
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
                if (!(Test-DedupLocalPath -Path $quarantine -CloudRoots $cloudRoots -AllowMissing)) {
                    throw 'Unsafe quarantine path.'
                }
                # Resolve the selected destination, leaving an occupied original alone on alternate restores.
                $resolvedDestination = Resolve-DedupLocalSafePath -Path $destination -CloudRoots $cloudRoots -AllowMissing
                if ($alternate) {
                    $destination = $resolvedDestination
                    $volume = [IO.Path]::GetPathRoot($quarantine)
                    if (!$destination -or [IO.Path]::GetPathRoot($destination) -ne $volume -or
                        (Test-DedupPathPrefix -Path $destination -Prefix (Get-DedupQuarantineRoot $volume))) {
                        throw 'RestorePath must be a safe path on the same volume outside quarantine.'
                    }
                }
                if (!$resolvedDestination -or (Test-DedupStateEntry -Path $resolvedDestination -StateDirectory $StateDirectory)) {
                    throw 'Restore destination is unsafe or reserved for operational state or recovery.'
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
