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
