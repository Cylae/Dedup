function Get-DedupLogicalDisk {
    try { Get-CimInstance -ClassName Win32_LogicalDisk -OperationTimeoutSec 15 }
    catch { throw "Cannot establish local volume safety from Win32_LogicalDisk: $_" }
}

function Test-DedupDrivePath {
    param([string]$Path)
    return ($Path -notmatch '^[A-Za-z]:' -and
        $Path -match '^[\p{L}\p{N}_.+@](?:[\p{L}\p{N}_.+@ -]*[\p{L}\p{N}_.+@-])?:')
}

function Normalize-DedupPath {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseApprovedVerbs', '',
        Justification = 'Private path normalization preserves non-display path and provider semantics.')]
    param(
        [Parameter(Mandatory)][string]$Path,
        [ValidateSet('Local','Drive')][string]$Source = 'Local'
    )
    if ($Source -eq 'Drive') {
        if (!(Test-DedupDrivePath $Path)) {
            throw "Invalid configured rclone remote path: $Path"
        }
        $separator = $Path.IndexOf(':')
        $relative = $Path.Substring($separator + 1).Replace('\', '/').Trim('/') -replace '/+', '/'
        if ($relative -match '(^|/)\.{1,2}(/|$)' -or $relative.Contains([char]0)) {
            throw "Ambiguous rclone path: $Path"
        }
        return $Path.Substring(0, $separator + 1) + $relative
    }

    $clean = $Path.Replace('/', '\')
    if ($clean.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) {
        $clean = '\\' + $clean.Substring(8)
    } elseif ($clean.StartsWith('\\?\', [StringComparison]::OrdinalIgnoreCase)) {
        $clean = $clean.Substring(4)
        if ($clean -notmatch '^[A-Za-z]:\\') { throw "Unsupported Windows device path: $Path" }
    }
    if ($clean.StartsWith('\\.\') -or $clean.StartsWith('\\?\') -or $clean -match '^[A-Za-z]:(?!\\)') {
        throw "Unsupported Windows path: $Path"
    }
    $baseDirectory = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.Path
    $full = [IO.Path]::GetFullPath($clean, $baseDirectory)
    if ($full -notmatch '^[A-Za-z]:\\|^\\\\[^\\]+\\[^\\]+') {
        throw "Unsupported Windows path: $Path"
    }
    $root = [IO.Path]::GetPathRoot($full)
    $relative = $full.Substring($root.Length)
    foreach ($segment in $relative.Split('\', [StringSplitOptions]::RemoveEmptyEntries)) {
        if ($segment -match '[<>:"|?*\x00-\x1f]|[. ]$|^(?i:CON|PRN|AUX|NUL|COM[1-9\u00b9\u00b2\u00b3]|LPT[1-9\u00b9\u00b2\u00b3])(?:\.|$)') {
            throw "Ambiguous Windows path: $Path"
        }
    }
    if ($relative.Length -eq 0) { return $root }
    return $full.TrimEnd('\')
}

function Test-DedupPathPrefix {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Prefix,
        [ValidateSet('Local','Drive')][string]$Source = 'Local'
    )
    $full = Normalize-DedupPath $Path $Source
    $base = Normalize-DedupPath $Prefix $Source
    $comparison = [StringComparison]::OrdinalIgnoreCase
    if ($Source -eq 'Drive') {
        $fullParts = $full.Split(':', 2)
        $baseParts = $base.Split(':', 2)
        # A profile supplied by the environment can match multiple spellings of its name.
        if (![string]::Equals($fullParts[0], $baseParts[0], [StringComparison]::OrdinalIgnoreCase)) { return $false }
        $full = $fullParts[1]
        $base = $baseParts[1]
        if (!$base.Length) { return $true }
        $comparison = [StringComparison]::Ordinal
    }
    if ([string]::Equals($full, $base, $comparison)) { return $true }
    if ($Source -eq 'Drive') {
        $base += '/'
    } elseif (!$base.EndsWith('\')) {
        $base += '\'
    }
    return $full.StartsWith($base, $comparison)
}

function Test-DedupCloudVolume {
    param([Parameter(Mandatory)]$Volume)
    $evidence = foreach ($property in @('ProviderName','FileSystem','Description','FilterDriver','DriverName')) {
        $field = $Volume.PSObject.Properties[$property]
        if ($null -ne $field) { [string]$field.Value }
    }
    if (($evidence -join ' ') -match '(?i)google\s*drive|drive\s*file\s*stream|drivefs|onedrive|dropbox|icloud|dokan|winfsp|cbflt|rclone') {
        return $true
    }
    foreach ($property in 'VolumeName','VolumeLabel') {
        $field = $Volume.PSObject.Properties[$property]
        if ($null -ne $field -and [string]$field.Value -match '^(Google Drive|Google DriveFS|Drive File Stream|OneDrive|Dropbox|iCloud Drive)$') {
            return $true
        }
    }
    return $false
}

function Get-DedupCloudRoots {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'Private discovery returns all exclusions for one consistent traversal policy.')]
    param([string[]]$CustomCloudExclusions = @())
    $roots = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($root in $CustomCloudExclusions) {
        $null = $roots.Add((Normalize-DedupPath $root))
    }
    $candidates = @($env:OneDrive, $env:OneDriveConsumer, $env:OneDriveCommercial)
    if ($env:USERPROFILE) {
        $candidates += @(
            [IO.Path]::Combine($env:USERPROFILE, 'Dropbox'),
            [IO.Path]::Combine($env:USERPROFILE, 'iCloudDrive'),
            [IO.Path]::Combine($env:USERPROFILE, 'iCloudPhotos')
        )
    }
    $accountsKey = 'HKCU:\Software\Microsoft\OneDrive\Accounts'
    try {
        if (Test-Path -LiteralPath $accountsKey) {
            foreach ($account in Get-ChildItem -LiteralPath $accountsKey) {
                $folder = [string]$account.GetValue('UserFolder')
                if ($folder -match '^[A-Za-z]:\\') { $candidates += $folder }
            }
        }
    } catch { Write-Verbose "Could not read OneDrive accounts: $_" }
    $registryRoot = 'HKCU:\Software\Google\DriveFS'
    try {
        if (Test-Path -LiteralPath $registryRoot) {
            foreach ($key in @((Get-Item -LiteralPath $registryRoot)) + @(Get-ChildItem -LiteralPath $registryRoot -Recurse)) {
                foreach ($valueName in $key.GetValueNames()) {
                    if ($valueName -match '^(MountPoint|MountPath|DriveLetter|MountLocation|DefaultMountPoint|DefaultDriveLetter)$') {
                        $value = [string]$key.GetValue($valueName)
                        if ($value -match '^([A-Za-z]):?\\?$') { $value = "$($Matches[1]):\" }
                        if ($value -match '^[A-Za-z]:\\|^\\\\') { $candidates += $value }
                    }
                }
            }
        }
    } catch { Write-Verbose "Could not read DriveFS mount configuration: $_" }
    foreach ($disk in @(Get-DedupLogicalDisk)) {
        $driverPath = [DedupMaster.Native.DedupNativeV3]::GetDosDeviceTarget($disk.DeviceID)
        if ((Test-DedupCloudVolume $disk) -or $disk.DriveType -eq 4 -or $driverPath.StartsWith('\??\') -or
            (Test-DedupCloudVolume ([pscustomobject]@{ FilterDriver = $driverPath }))) {
            $candidates += "$($disk.DeviceID)\"
        }
    }
    foreach ($root in $candidates | Where-Object { $_ }) {
        $null = $roots.Add((Normalize-DedupPath $root))
    }
    # Read provider configuration only once the volume and ancestor exclusions are known.
    foreach ($base in @($env:LOCALAPPDATA, $env:APPDATA) | Where-Object { $_ }) {
        $dropboxConfig = [IO.Path]::Combine($base, 'Dropbox', 'info.json')
        try {
            if (Test-DedupLocalPath -Path $dropboxConfig -CloudRoots @($roots)) {
                $accounts = Read-DedupJson -Path $dropboxConfig
                foreach ($account in $accounts.Values) {
                    if ($account -is [Collections.IDictionary] -and $account['path']) {
                        $null = $roots.Add((Normalize-DedupPath $account['path']))
                    }
                }
            }
        } catch { Write-Verbose "Could not read Dropbox configuration: $_" }
    }
    # Resolve DOS short names from directory metadata without traversing excluded roots.
    $knownRoots = @($roots)
    foreach ($root in $knownRoots) {
        if ($root.StartsWith('\\') -or !$root.Contains('~')) { continue }
        $parent = [IO.Path]::GetDirectoryName($root)
        if (!$parent) { continue }
        $canonicalParent = Resolve-DedupLocalSafePath -Path $parent -CloudRoots $knownRoots
        if (!$canonicalParent) { continue }
        $leaf = [IO.Path]::Combine($canonicalParent, [IO.Path]::GetFileName($root))
        try {
            $metadata = [DedupMaster.Native.DedupNativeV3]::GetMetadata($leaf)
            if ($metadata.Name) { $null = $roots.Add([IO.Path]::Combine($canonicalParent, $metadata.Name)) }
        } catch { Write-Verbose "Could not resolve cloud exclusion '$root': $_" }
    }
    return @($roots)
}

function Test-DedupLocalPath {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string[]]$CloudRoots = @(),
        [switch]$AllowMissing
    )
    return [bool](Resolve-DedupLocalSafePath -Path $Path -CloudRoots $CloudRoots -AllowMissing:$AllowMissing)
}

function Resolve-DedupLocalSafePath {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string[]]$CloudRoots = @(),
        [switch]$AllowMissing
    )
    $full = Normalize-DedupPath $Path
    if ($full.StartsWith('\\')) { return }
    # Discovery already normalizes each root. Re-normalizing every prefix of every
    # file in a large directory is expensive and can change relative-path meaning.
    $comparison = [StringComparison]::OrdinalIgnoreCase
    foreach ($root in $CloudRoots) {
        if ($full.Equals($root, $comparison) -or $full.StartsWith(($root.TrimEnd('\') + '\'), $comparison)) { return }
    }
    $driveRoot = [IO.Path]::GetPathRoot($full)
    $canonical = $driveRoot
    $hasAlias = $false
    $parts = @('') + $full.Substring($driveRoot.Length).Split('\', [StringSplitOptions]::RemoveEmptyEntries)
    for ($index = 0; $index -lt $parts.Count; $index++) {
        $part = $parts[$index]
        $current = if ($part.Length) { [IO.Path]::Combine($canonical, $part) } else { $canonical }
        try {
            $metadata = [DedupMaster.Native.DedupNativeV3]::GetMetadata($current)
            if ([DedupMaster.Native.DedupNativeV3]::IsUnsafe($metadata.Attributes, $metadata.ReparseTag)) { return }
            if ($part.Length) {
                $canonical = [IO.Path]::Combine($canonical, $metadata.Name)
                if (!$metadata.Name.Equals($part, $comparison) -or $hasAlias) {
                    $hasAlias = $true
                    foreach ($root in $CloudRoots) {
                        if ($canonical.Equals($root, $comparison) -or $canonical.StartsWith(($root.TrimEnd('\') + '\'), $comparison)) { return }
                    }
                }
            }
        } catch {
            $cause = $_.Exception.GetBaseException()
            if ($AllowMissing -and $index -gt 0 -and $cause -is [ComponentModel.Win32Exception] -and $cause.NativeErrorCode -in 2,3) {
                $proposed = [IO.Path]::Combine($canonical, ($parts[$index..($parts.Count - 1)] -join '\'))
                if ($hasAlias) {
                    foreach ($root in $CloudRoots) {
                        if ($proposed.Equals($root, $comparison) -or $proposed.StartsWith(($root.TrimEnd('\') + '\'), $comparison)) { return }
                    }
                }
                return $proposed
            }
            return
        }
    }
    return $canonical
}

function New-DedupSafeDirectory {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The action caller enforces the execution token and durable intent before working directory creation. Reports are explicit outputs.')]
    param([Parameter(Mandatory)][string]$Path, [string[]]$CloudRoots)

    if (-not (Test-DedupLocalPath -Path $Path -CloudRoots $CloudRoots -AllowMissing)) {
        throw "SAFETY_ABORT: Unsafe destination directory '$Path'."
    }
    [void][IO.Directory]::CreateDirectory([DedupMaster.Native.DedupNativeV3]::LongPath($Path))
    if (-not (Test-DedupLocalPath -Path $Path -CloudRoots $CloudRoots)) {
        throw "SAFETY_ABORT: Destination directory changed '$Path'."
    }
}

function Test-DedupOccupiedPath {
    param([Parameter(Mandatory)][string]$Path)

    try {
        [void][IO.File]::GetAttributes([DedupMaster.Native.DedupNativeV3]::LongPath($Path))
        return $true
    }
    catch [IO.FileNotFoundException] { return $false }
    catch [IO.DirectoryNotFoundException] { return $false }
}

function Test-DedupStateEntry {
    param([string]$Path, [string]$StateDirectory)

    # Interrupted swaps can leave the sole original data under a sibling name.
    if ($Path -match '\.dedup_bak_[0-9a-f]{32}$|\\(?:_DedupMaster_Quarantine|\$RECYCLE\.BIN)(?:\\|$)') { return $true }
    if (!$StateDirectory) { return $false }
    # StateDirectory may also contain user data. Reserve only the journal tree,
    # operational files and their atomic write temporaries.
    $prefix = $StateDirectory.TrimEnd('\') + '\'
    return ($Path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and
        $Path.Substring($prefix.Length) -match '^(?:manifests|(?:config\.json|hash_cache\.json(?:\.lock)?|last_scan_v3\.json)(?:\.[0-9a-f]{32}\.tmp)?)(?:\\|$)')
}
