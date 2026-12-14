function Get-DedupDriveInventory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Remote,
        [string[]] $CloudRoots,
        [long] $MinSizeBytes = 0,
        [switch] $IncludeEmpty,
        [string[]] $ExcludedExtensions = @(),
        [string[]] $ProtectedPaths = @(),
        [ValidateRange(1, 86400)] [int] $TimeoutSeconds = 3600,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    $root = Normalize-DedupPath -Path $Remote -Source Drive
    Assert-DedupDriveBackend -Path $root -CloudRoots $CloudRoots -CancellationToken $CancellationToken -TimeoutSeconds ([Math]::Min(120, $TimeoutSeconds))
    $prefix = if ($root.EndsWith(':', [StringComparison]::Ordinal)) { $root } else { "$root/" }
    $connectionPath = ConvertTo-DedupDriveConnectionPath -Path $root
    $arguments = @('lsjson', $connectionPath, '--recursive', '--files-only', '--fast-list', '--hash',
        '--hash-type', 'SHA-256', '--hash-type', 'MD5', '--drive-skip-shortcuts=true',
        '--drive-skip-gdocs=true', '--drive-trashed-only=false')
    Invoke-DedupRclone -ArgumentList $arguments -CloudRoots $CloudRoots -TimeoutSeconds $TimeoutSeconds -CancellationToken $CancellationToken -StreamJsonArray |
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
