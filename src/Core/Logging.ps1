function Assert-DedupJsonKey {
    param([string]$Json, [string]$Kind)

    # ConvertFrom-Json keeps the last occurrence of a repeated property. Inspect
    # the exact input before conversion so an earlier protection cannot disappear.
    $document = [Text.Json.JsonDocument]::Parse($Json)
    try {
        if ($document.RootElement.ValueKind -ne [Text.Json.JsonValueKind]::Object) {
            throw "$Kind must contain a JSON object."
        }
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($field in $document.RootElement.EnumerateObject()) {
            if (!$seen.Add($field.Name)) { throw "SAFETY_ABORT: Duplicate $Kind key." }
        }
    } finally { $document.Dispose() }
}

function Read-DedupJson {
    param([Parameter(Mandatory)][string]$Path, [switch]$Configuration)
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $data = [IO.File]::ReadAllBytes([DedupMaster.Native.DedupNativeV3]::LongPath($Path))
    $json = $utf8.GetString($data)
    if ($Configuration) { Assert-DedupJsonKey -Json $json -Kind configuration }
    $document = ConvertFrom-Json -InputObject $json -AsHashtable -Depth 100 -NoEnumerate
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
