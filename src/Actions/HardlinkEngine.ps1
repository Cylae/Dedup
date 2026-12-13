function Invoke-DedupHardlinkSwap {
    param(
        [Parameter(Mandatory)]$Survivor,
        [Parameter(Mandatory)]$Target,
        [Parameter(Mandatory)][string]$BackupPath
    )

    [DedupMaster.Native.DedupNativeV3]::ReplaceWithHardlinkAtomic(
        $Target.FullPath, $Survivor.FullPath, $BackupPath, $Target.SHA256, $Target.InodeKey, $Survivor.InodeKey,
        [string[]]$Survivor.PeerPaths, $Target.LastWriteTimeUtcTicks, $Survivor.LastWriteTimeUtcTicks
    )
}
