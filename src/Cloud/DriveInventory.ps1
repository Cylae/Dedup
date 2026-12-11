function ConvertTo-DedupDriveEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Item,
        [Parameter(Mandatory)] [string] $FullPath,
        [string[]] $ProtectedPaths = @()
    )

    if ($Item['IsDir'] -ne $false -or [string]::IsNullOrWhiteSpace($Item['ID']) -or $Item['OrigID']) { return }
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
    if ($md5 -notmatch '^[0-9a-f]{32}$') { $md5 = '' }
    if ($sha256 -notmatch '^[0-9a-f]{64}$') { $sha256 = '' }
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

function Get-DedupDriveInventory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Remote,
        [long] $MinSizeBytes = 0,
        [switch] $IncludeEmpty,
        [string[]] $ExcludedExtensions = @(),
        [string[]] $ProtectedPaths = @(),
        [ValidateRange(1, 86400)] [int] $TimeoutSeconds = 3600,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    $root = Normalize-DedupPath -Path $Remote -Source Drive
    Assert-DedupDriveBackend -Path $root -CancellationToken $CancellationToken
    $prefix = if ($root.EndsWith(':', [StringComparison]::Ordinal)) { $root } else { "$root/" }
    $connectionPath = ConvertTo-DedupDriveConnectionPath -Path $root
    $arguments = @('lsjson', $connectionPath, '--recursive', '--files-only', '--fast-list', '--hash',
        '--hash-type', 'SHA-256', '--hash-type', 'MD5', '--drive-skip-shortcuts=true',
        '--drive-skip-gdocs=true', '--drive-trashed-only=false')
    Invoke-DedupRclone -ArgumentList $arguments -TimeoutSeconds $TimeoutSeconds -CancellationToken $CancellationToken -StreamJsonArray |
        ForEach-Object {
            $item = $_
            $relative = [string]$item['Path']
            if ($relative -and $relative -notmatch '(^|/)\.{1,2}(/|$)|^/|/$|//|[\\\x00]') {
                $path = Normalize-DedupPath -Path ($prefix + $relative) -Source Drive
                $extension = [System.IO.Path]::GetExtension($relative).ToLowerInvariant()
                $entry = $null
                if ($extension -notin $ExcludedExtensions) {
                    $entry = ConvertTo-DedupDriveEntry -Item $item -FullPath $path -ProtectedPaths $ProtectedPaths
                    if ($entry -and ($entry.SizeBytes -lt $MinSizeBytes -or ($entry.SizeBytes -eq 0 -and -not $IncludeEmpty))) {
                        $entry = $null
                    }
                }
                # Ineligible objects can still make an otherwise eligible path ambiguous.
                [pscustomobject]@{ FullPath = $path; DriveId = [string]$item['ID']; Entry = $entry }
            } elseif ($item['ID']) {
                # Windows rclone cannot address these listing paths without rewriting them.
                [pscustomobject]@{ FullPath = ''; DriveId = [string]$item['ID']; Entry = $null }
            }
        }
}
