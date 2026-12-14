function ConvertFrom-DedupDriveObject {
    param([Parameter(Mandatory)][string]$Json)

    # Keep path and ID strings literal, including names formatted like ISO timestamps.
    # PowerShell 7.4 ConvertFrom-Json coerces those strings to DateTime.
    $document = [Text.Json.JsonDocument]::Parse($Json)
    try {
        $item = @{}
        foreach ($field in $document.RootElement.EnumerateObject()) {
            switch ($field.Name) {
                { $_ -in 'Path','ID','OrigID','ModTime' } { $item.Add($field.Name, $field.Value.GetString()) }
                'IsDir' { $item.Add('IsDir', $field.Value.GetBoolean()) }
                'Size' { $item.Add('Size', $field.Value.GetInt64()) }
                'Hashes' {
                    $hashes = @{}
                    foreach ($digest in $field.Value.EnumerateObject()) {
                        # rclone uses md5 and sha256. Also accept legacy MD5 and SHA-256.
                        $key = $digest.Name.Replace('-', '')
                        if ($key -in 'MD5','SHA256') { $hashes.Add($key, $digest.Value.GetString()) }
                    }
                    $item.Add('Hashes', $hashes)
                }
            }
        }
        return $item
    } finally { $document.Dispose() }
}

function ConvertTo-DedupDriveEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Item,
        [Parameter(Mandatory)] [string] $FullPath,
        [string[]] $ProtectedPaths = @()
    )

    if ($Item['IsDir'] -isnot [bool] -or $Item['IsDir'] -or [string]::IsNullOrWhiteSpace($Item['ID']) -or $Item['OrigID']) { return }
    $size = 0L
    if (-not [long]::TryParse([string]$Item['Size'], [ref]$size) -or $size -lt 0) { return }
    $modified = [DateTimeOffset]::MinValue
    if ($Item['ModTime'] -is [DateTime]) {
        $modified = [DateTimeOffset]$Item['ModTime']
    } elseif (-not [DateTimeOffset]::TryParse([string]$Item['ModTime'], [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$modified)) { return }
    $hashes = $Item['Hashes']
    if ($hashes -isnot [System.Collections.IDictionary]) { return }
    $md5 = [string]$hashes['MD5']
    $sha256 = [string]($hashes['SHA-256'] ?? $hashes['SHA256'])
    if ($md5 -and $md5 -notmatch '\A[0-9a-f]{32}\z') { return }
    if ($sha256 -and $sha256 -notmatch '\A[0-9a-f]{64}\z') { return }
    if (-not ($sha256 -or $md5)) { return }
    [pscustomobject]@{
        Source = 'Drive'
        FullPath = $FullPath
        SizeBytes = $size
        ModifiedUtc = $modified.UtcDateTime.ToString('O')
        LastWriteTimeUtcTicks = $modified.UtcTicks
        MD5 = $md5.ToUpperInvariant()
        SHA256 = $sha256.ToUpperInvariant()
        QuickHash = ''
        DriveId = [string]$Item['ID']
        InodeKey = ''
        PeerPaths = @($FullPath)
        InScopePeerPaths = @($FullPath)
        LinkCount = 1
        IsProtected = Test-DedupProtectedPath -Path $FullPath -Source Drive -ProtectedPaths $ProtectedPaths
        IsPeerGraphComplete = $true
        VolumeSerialNumber = $null
        FileSystem = ''
        VolumeRoot = ''
        Deleted = $false
    }
}
