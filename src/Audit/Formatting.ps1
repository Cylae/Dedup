function Format-DedupIecSize {
    param([AllowNull()][object]$Bytes)

    if ($null -eq $Bytes) { return 'Unavailable' }
    if ($Bytes -ge 1TB) { return ('{0:N3} TiB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N3} GiB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N3} MiB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N3} KiB' -f ($Bytes / 1KB)) }
    '{0:N0} bytes' -f $Bytes
}
