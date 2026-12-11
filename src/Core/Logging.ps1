function Read-DedupJson {
    param([Parameter(Mandatory)][string]$Path)
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $data = [IO.File]::ReadAllBytes([DedupMaster.Native.DedupNativeV3]::LongPath($Path))
    $document = ConvertFrom-Json -InputObject ($utf8.GetString($data)) -AsHashtable -Depth 100 -NoEnumerate
    return ,$document
}

function Write-DedupJsonAtomic {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Value)
    if (!(Test-DedupLocalPath -Path $Path -AllowMissing)) { throw "SAFETY_ABORT: Unsafe JSON output path: $Path" }
    $full = [DedupMaster.Native.DedupNativeV3]::LongPath($Path)
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($full))
    $temporary = "$full.$([guid]::NewGuid().ToString('N')).tmp"
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $bytes = $utf8.GetBytes((ConvertTo-Json -InputObject $Value -Depth 100 -Compress -WarningAction Stop) + "`n")
    $created = $false
    try {
        $stream = [IO.FileStream]::new($temporary, 'CreateNew', 'Write', 'None', 65536, 'WriteThrough')
        $created = $true
        try {
            $stream.Write($bytes)
            $stream.Flush($true)
        } finally { $stream.Dispose() }
        [IO.File]::Move($temporary, $full, $true)
    } finally {
        if ($created -and [IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Get-DedupTimestamp {
    return [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffffffZ', [Globalization.CultureInfo]::InvariantCulture)
}
