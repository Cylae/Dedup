# Resolve only in-memory evidence here. Live evidence is checked again for each operation.
function Get-DedupEndpointKey {
    param([string]$Path, [string]$Source)

    $normalized = Normalize-DedupPath -Path $Path -Source $Source
    if ($Source -eq 'Local') { return $normalized.ToUpperInvariant() }
    return $normalized
}

function Get-DedupEntryIdentity {
    param($Entry)

    if ($Entry.Source -eq 'Local' -and $Entry.InodeKey) {
        return "Local|$($Entry.InodeKey.ToUpperInvariant())"
    }
    if ($Entry.Source -eq 'Drive' -and $Entry.DriveId) { return "Drive|$($Entry.DriveId)" }
    throw 'SAFETY_ABORT: Missing file identity in the scan.'
}

function Resolve-DedupBatchPlan {
    param(
        [Parameter(Mandatory)]$Scan,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Plan,
        [string[]]$ProtectedPaths,
        [string[]]$ExcludedExtensions,
        [switch]$OverrideProtection,
        [switch]$AllowPeerRemoval
    )

    $groups = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($group in $Scan.Groups) {
        if (!$groups.TryAdd($group.Id, $group)) { throw 'SAFETY_ABORT: Duplicate scan group ID.' }
    }

    $indexes = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $targets = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $survivors = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $links = [Collections.Generic.Dictionary[string,int]]::new([StringComparer]::Ordinal)
    $operations = [Collections.Generic.List[object]]::new()

    foreach ($row in $Plan) {
        $group = $groups[$row.GroupId]
        if (!$group) { throw 'SAFETY_ABORT: The plan references an unknown group.' }
        # Index a touched group once, even when hundreds of rows share a survivor.
        if (!$indexes.ContainsKey($group.Id)) {
            $index = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
            foreach ($entry in $group.Entries) {
                if ($entry.Deleted) { continue }
                $key = Get-DedupEndpointKey -Path $entry.FullPath -Source $entry.Source
                if (!$index.TryAdd($key, $entry)) { throw 'SAFETY_ABORT: Ambiguous active path in the scan.' }
            }
            $indexes.Add($group.Id, $index)
        }
        $index = $indexes[$group.Id]
        if (!$row.PSObject.Properties['TargetSource'] -or !$row.PSObject.Properties['SurvivorSource']) {
            throw 'SAFETY_ABORT: The plan is missing endpoint sources.'
        }
        $target = $index[(Get-DedupEndpointKey -Path $row.TargetPath -Source $row.TargetSource)]
        $survivor = $index[(Get-DedupEndpointKey -Path $row.SurvivorPath -Source $row.SurvivorSource)]
        if (!$target -or !$survivor -or $row.TargetSource -ne $target.Source -or $row.SurvivorSource -ne $survivor.Source) {
            throw 'SAFETY_ABORT: The plan requires active endpoints in the same scan group.'
        }

        $targetId = Get-DedupEntryIdentity -Entry $target
        $survivorId = Get-DedupEntryIdentity -Entry $survivor
        if (!$targets.Add($targetId)) { throw 'SAFETY_ABORT: A file is targeted more than once.' }
        [void]$survivors.Add($survivorId)
        if ($targets.Contains($survivorId) -or $survivors.Contains($targetId)) {
            throw 'SAFETY_ABORT: A survivor cannot also be a target in the same batch.'
        }
        if ($row.PeerCount -ne $target.LinkCount -or $row.SizeBytes -ne $target.SizeBytes) {
            throw 'SAFETY_ABORT: Target size or peer count differs from the reviewed plan.'
        }
        if ($ExcludedExtensions) {
            foreach ($endpoint in $target, $survivor) {
                if (Test-DedupExcludedEntry -Entry $endpoint -ExcludedExtensions $ExcludedExtensions) {
                    throw 'SAFETY_ABORT: An endpoint or hardlink peer has an excluded extension.'
                }
            }
        }
        if ($target.Source -eq 'Local' -and (!$target.IsPeerGraphComplete -or
                $target.InScopePeerPaths.Count -ne $target.LinkCount -or ($target.LinkCount -gt 1 -and !$AllowPeerRemoval))) {
            throw 'SAFETY_ABORT: Hardlink peers require explicit allowance and complete in-scope coverage.'
        }
        if (-not $OverrideProtection -and (Test-DedupEntryProtection -Entry $target -ProtectedPaths $ProtectedPaths)) {
            throw "SAFETY_ABORT: Protected target '$($target.FullPath)'."
        }
        $algorithm = Get-DedupPairAlgorithm -Survivor $survivor -Target $target
        $action = [string]$row.Action
        if ($action -notin @('QuarantineLocal', 'HardlinkLocal', 'TrashDrive') -or
            ($action -eq 'TrashDrive' -and $target.Source -ne 'Drive') -or
            ($action -ne 'TrashDrive' -and $target.Source -ne 'Local')) {
            throw 'SAFETY_ABORT: The plan action does not match the target.'
        }
        if ($action -eq 'HardlinkLocal' -and (
                -not (Test-DedupCanHardlink -Survivor $survivor -Target $target) -or
                (-not $OverrideProtection -and (Test-DedupEntryProtection -Entry $survivor -ProtectedPaths $ProtectedPaths)))) {
            throw 'SAFETY_ABORT: The planned hardlink is ineligible or would mutate a protected survivor.'
        }
        if ($action -eq 'HardlinkLocal') {
            if (!$links.ContainsKey($survivorId)) { $links.Add($survivorId, $survivor.LinkCount) }
            $links[$survivorId]++
            if ($links[$survivorId] -gt 1023) { throw 'SAFETY_ABORT: Planned hardlinks exceed the NTFS link limit.' }
        }
        $operations.Add([pscustomobject]@{
            Group = $group
            Target = $target
            Survivor = $survivor
            Action = $action
            Algorithm = $algorithm
        })
    }
    return $operations.ToArray()
}
