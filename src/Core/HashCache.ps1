function Read-DedupHashCache {
    param([string]$StateDirectory)
    $cache = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $path = [IO.Path]::Combine((Get-DedupStateDirectory $StateDirectory), 'hash_cache.json')
    if (!(Test-DedupLocalPath -Path $path -AllowMissing)) { throw "SAFETY_ABORT: Unsafe hash cache path: $path" }
    if (![IO.File]::Exists($path)) { return ,$cache }
    try {
        $snapshot = Read-DedupJson -Path $path
        if ($snapshot.SchemaVersion -ne 2) { return ,$cache }
        $threshold = [DateTimeOffset]::UtcNow.AddDays(-90)
        foreach ($entry in $snapshot.Entries.GetEnumerator()) {
            $timestamp = [DateTimeOffset]$entry.Value.CachedAtUtc
            if ($timestamp -ge $threshold) { $cache[$entry.Key] = $entry.Value }
        }
    } catch {
        Write-Verbose "Ignoring unreadable hash cache: $_"
        $cache.Clear()
    }
    return ,$cache
}

function Save-DedupHashCache {
    param([string]$StateDirectory, [Parameter(Mandatory)][Collections.IDictionary]$Cache)
    $path = [IO.Path]::Combine((Get-DedupStateDirectory $StateDirectory), 'hash_cache.json')
    $longPath = [DedupMaster.Native.DedupNativeV3]::LongPath($path)
    if (!(Test-DedupLocalPath -Path "$path.lock" -AllowMissing)) { throw "SAFETY_ABORT: Unsafe hash cache lock path: $path" }
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($longPath))
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    $lock = $null
    do {
        try { $lock = [IO.FileStream]::new("$longPath.lock", 'OpenOrCreate', 'ReadWrite', 'None') }
        catch [IO.IOException] {
            if ($deadline.Elapsed.TotalSeconds -ge 5) { throw }
            Start-Sleep -Milliseconds 50
        }
    } until ($null -ne $lock)
    try {
        $merged = Read-DedupHashCache -StateDirectory $StateDirectory
        foreach ($entry in $Cache.GetEnumerator()) {
            if (!$merged.ContainsKey($entry.Key) -or [DateTimeOffset]$merged[$entry.Key].CachedAtUtc -le [DateTimeOffset]$entry.Value.CachedAtUtc) {
                $merged[$entry.Key] = $entry.Value
            }
        }
        Write-DedupJsonAtomic -Path $path -Value @{ SchemaVersion = 2; Entries = $merged }
    } finally { $lock.Dispose() }
}
