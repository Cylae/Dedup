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
