function Get-DedupInspectionScope {
    param(
        [string]$StateDirectory,
        [System.Collections.IDictionary]$Config,
        [string[]]$CustomCloudExclusions,
        [string[]]$ProtectedPaths
    )

    $exclusions = @($CustomCloudExclusions; if ($Config) { $Config['CustomCloudExclusions'] })
    $exclusions = @($exclusions | Where-Object { $_ })
    $saved = Get-DedupConfig -StateDirectory $StateDirectory -CustomCloudExclusions $exclusions
    $exclusions += $saved.CustomCloudExclusions
    $prefixes = @($ProtectedPaths; $saved.ProtectedPaths; if ($Config) { $Config['ProtectedPaths'] })
    [pscustomobject]@{
        CloudRoots = @(Get-DedupCloudRoots -CustomCloudExclusions $exclusions)
        ProtectedPaths = @($prefixes | Where-Object { $_ })
    }
}

function Get-DedupDriveFsCacheSetting {
    param([string]$RegistryPath)

    [Microsoft.Win32.Registry]::GetValue($RegistryPath, 'ContentCachePath', $null)
}

function Get-DedupDriveFsCacheRoot {
    param([System.Collections.Generic.List[string]]$Errors)

    # Drive for desktop resolves policy, user preferences, then host defaults.
    $registryPaths = @(
        'HKEY_LOCAL_MACHINE\SOFTWARE\Policies\Google\DriveFS'
        'HKEY_CURRENT_USER\SOFTWARE\Google\DriveFS'
        'HKEY_LOCAL_MACHINE\SOFTWARE\Google\DriveFS'
    )
    foreach ($key in $registryPaths) {
        try {
            $value = Get-DedupDriveFsCacheSetting -RegistryPath $key
            if ($null -eq $value) { continue }
            if ($value -isnot [string] -or -not $value.Trim()) { throw 'ContentCachePath must be a nonempty string.' }
            return [Environment]::ExpandEnvironmentVariables($value.Trim())
        } catch {
            $Errors.Add("$key - $($_.Exception.Message)")
            return
        }
    }
    if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Google/DriveFS' }
}

function Measure-DedupDriveFsCache {
    param([string]$Path, [string[]]$CloudRoots)

    $directories = [System.Collections.Generic.Stack[string]]::new()
    $directories.Push($Path)
    [long]$bytes = 0
    [long]$files = 0
    [long]$skipped = 0
    $issues = [System.Collections.Generic.List[string]]::new()
    while ($directories.Count) {
        $directory = $directories.Pop()
        try {
            if (-not (Test-DedupLocalPath -Path $directory -CloudRoots $CloudRoots)) {
                $skipped++
                continue
            }
            $longDirectory = [DedupMaster.Native.DedupNativeV3]::LongPath($directory)
            :entries foreach ($entry in [System.IO.DirectoryInfo]::new($longDirectory).EnumerateFileSystemInfos()) {
                try {
                    foreach ($cloudRoot in $CloudRoots) {
                        if (Test-DedupPathPrefix -Path $entry.FullName -Prefix $cloudRoot -Source Local) {
                            $skipped++
                            continue entries
                        }
                    }
                    $meta = [DedupMaster.Native.DedupNativeV3]::GetMetadata($entry.FullName)
                    if ([DedupMaster.Native.DedupNativeV3]::IsUnsafe([uint32]$meta.Attributes, [uint32]$meta.ReparseTag)) {
                        $skipped++
                    } elseif (($meta.Attributes -band [System.IO.FileAttributes]::Directory) -ne 0) {
                        $directories.Push($entry.FullName)
                    } else {
                        $bytes += $meta.SizeBytes
                        $files++
                    }
                } catch {
                    $issues.Add("$($entry.FullName) - $($_.Exception.Message)")
                }
            }
        } catch {
            $issues.Add("$directory - $($_.Exception.Message)")
        }
    }

    [pscustomobject]@{
        Account = [System.IO.Path]::GetFileName([System.IO.Path]::GetDirectoryName($Path))
        CachePath = $Path
        SizeBytes = $bytes
        SizeIec = Format-DedupIecSize $bytes
        Files = $files
        SkippedEntries = $skipped
        Errors = $issues.ToArray()
    }
}

function Get-DedupDriveFsCacheInventory {
    param([string[]]$CloudRoots, [string[]]$CacheRoot)

    $issues = [System.Collections.Generic.List[string]]::new()
    $explicitRoots = [bool]$CacheRoot
    if (-not $explicitRoots) { $CacheRoot = @(Get-DedupDriveFsCacheRoot -Errors $issues) }
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $caches = [System.Collections.Generic.List[object]]::new()
    foreach ($directory in $CacheRoot) {
        try {
            if (-not [System.IO.Path]::IsPathFullyQualified($directory)) {
                $issues.Add("Cache root must be an absolute path: $directory")
                continue
            }
            $root = Resolve-DedupLocalSafePath -Path $directory -CloudRoots $CloudRoots -AllowMissing
            if (-not $root) {
                $issues.Add("Cache root is unsafe or inaccessible: $directory")
                continue
            }
            $longRoot = [DedupMaster.Native.DedupNativeV3]::LongPath($root)
            if (-not [System.IO.Directory]::Exists($longRoot)) { continue }
            # Discovered roots contain account folders, even if the configured root is named content_cache.
            if ($explicitRoots -and [System.IO.Path]::GetFileName($root) -eq 'content_cache') {
                if ($seen.Add($root)) { $caches.Add((Measure-DedupDriveFsCache -Path $root -CloudRoots $CloudRoots)) }
                continue
            }
            foreach ($account in [System.IO.Directory]::EnumerateDirectories($longRoot)) {
                $safeAccount = Resolve-DedupLocalSafePath -Path $account -CloudRoots $CloudRoots
                if (-not $safeAccount) {
                    $issues.Add("Cache account location is unsafe or inaccessible: $account")
                    continue
                }
                $candidate = [System.IO.Path]::Combine($safeAccount, 'content_cache')
                $cache = Resolve-DedupLocalSafePath -Path $candidate -CloudRoots $CloudRoots -AllowMissing
                if (-not $cache) {
                    $issues.Add("Cache location is unsafe or inaccessible: $candidate")
                    continue
                }
                if ([System.IO.Directory]::Exists([DedupMaster.Native.DedupNativeV3]::LongPath($cache)) -and $seen.Add($cache)) {
                    $caches.Add((Measure-DedupDriveFsCache -Path $cache -CloudRoots $CloudRoots))
                }
            }
        } catch {
            $issues.Add("$directory - $($_.Exception.Message)")
        }
    }

    [pscustomobject]@{ Caches = $caches.ToArray(); Errors = $issues.ToArray() }
}

function Get-DedupDriveFsProcess {
    param([switch]$AllSessions)

    $current = [System.Diagnostics.Process]::GetCurrentProcess()
    try {
        $processes = @(Get-Process -Name GoogleDriveFS -ErrorAction SilentlyContinue)
        foreach ($process in $processes) {
            if ($AllSessions -or $process.SessionId -eq $current.SessionId) {
                $process
            } else {
                $process.Dispose()
            }
        }
    } finally {
        $current.Dispose()
    }
}

function Test-DedupDriveFsRunning {
    param([switch]$CurrentSession)

    $running = @(Get-DedupDriveFsProcess -AllSessions:(-not $CurrentSession))
    foreach ($process in $running) { $process.Dispose() }
    return ($running.Count -gt 0)
}

function Test-DedupDriveFsExecutable {
    param([string]$Path, [string[]]$CloudRoots)

    if (-not $Path -or [System.IO.Path]::GetFileName($Path) -ne 'GoogleDriveFS.exe' -or
        -not (Test-DedupLocalPath -Path $Path -CloudRoots $CloudRoots) -or -not [System.IO.File]::Exists($Path)) {
        return $false
    }
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    return ($signature.Status -eq 'Valid' -and $signature.SignerCertificate.Subject -match '(^|,\s*)O=Google (LLC|Inc\.?)(,|$)')
}

function Find-DedupDriveFsExecutable {
    param([System.Diagnostics.Process[]]$Processes, [string[]]$CloudRoots)

    $paths = [System.Collections.Generic.List[string]]::new()
    foreach ($process in $Processes) {
        try {
            $paths.Add($process.MainModule.FileName)
        } catch {
            Write-Verbose "DriveFS process path is unavailable. $($_.Exception.Message)"
        }
    }

    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }) {
        foreach ($layout in 'Google/Drive File Stream', 'Google/DriveFS') {
            $installRoot = Join-Path $base $layout
            if (-not (Test-DedupLocalPath -Path $installRoot -CloudRoots $CloudRoots)) { continue }
            if (-not [System.IO.Directory]::Exists($installRoot)) { continue }
            $paths.Add((Join-Path $installRoot 'GoogleDriveFS.exe'))
            $versions = foreach ($directory in [System.IO.Directory]::EnumerateDirectories($installRoot)) {
                $version = $null
                if ([version]::TryParse([System.IO.Path]::GetFileName($directory), [ref]$version)) {
                    [pscustomobject]@{ Version = $version; Path = Join-Path $directory 'GoogleDriveFS.exe' }
                }
            }
            foreach ($candidate in $versions | Sort-Object Version -Descending) { $paths.Add($candidate.Path) }
        }
    }

    foreach ($candidate in $paths) {
        if (Test-DedupDriveFsExecutable -Path $candidate -CloudRoots $CloudRoots) { return $candidate }
    }
}

function Invoke-DriveFsCacheTool {
    <#
    .SYNOPSIS
    Inspects local Google Drive for desktop content caches.
    .DESCRIPTION
    The default invocation reports cache sizes. Live mode requires the exact PURGE
    token. Live operation verifies that Drive for desktop can be relaunched,
    closes it without terminating the process, and moves active caches to
    same-volume quarantine before relaunch. The manifest supports restoration.
    .EXAMPLE
    Invoke-DriveFsCacheTool
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param(
        [switch]$Live,
        [string]$ExecutionToken,
        [string[]]$CacheRoot,
        [string]$StateDirectory,
        [System.Collections.IDictionary]$Config,
        [string[]]$CustomCloudExclusions,
        [string[]]$ProtectedPaths
    )

    $execute = Confirm-DedupExecution -Live:$Live -ExecutionToken $ExecutionToken -RequiredToken PURGE
    if ($execute -and $CacheRoot) { throw 'SAFETY_ABORT: Live purge accepts only DriveFS account cache locations discovered from Windows settings.' }
    $scope = Get-DedupInspectionScope -StateDirectory $StateDirectory -Config $Config -CustomCloudExclusions $CustomCloudExclusions -ProtectedPaths $ProtectedPaths
    $cloudRoots = $scope.CloudRoots
    if ($execute) {
        Assert-DedupStateScope -StateDirectory $StateDirectory -CloudRoots $cloudRoots
        $StateDirectory = Get-DedupStateDirectory -StateDirectory $StateDirectory -CloudRoots $cloudRoots
    }
    $inventory = Get-DedupDriveFsCacheInventory -CloudRoots $cloudRoots -CacheRoot $CacheRoot
    $result = [pscustomobject]@{
        DryRun = -not $execute
        Status = 'Preview'
        Caches = $inventory.Caches
        Errors = $inventory.Errors
        ManifestPath = $null
        Quarantined = @()
        FreedBytes = 0L
        RelaunchRequested = $false
        RelaunchError = $null
    }
    if (-not $execute) { return $result }
    if ($inventory.Errors.Count) { throw "SAFETY_ABORT: Cache discovery was incomplete. $($inventory.Errors -join '; ')" }
    if (-not $inventory.Caches.Count) { $result.Status = 'NoCaches'; return $result }
    if ($inventory.Caches | Where-Object { $_.SkippedEntries -or $_.Errors.Count }) {
        throw 'SAFETY_ABORT: A cache contains unsafe entries or traversal errors.'
    }
    $prefixes = @(Resolve-DedupProtectedPath -ProtectedPaths $scope.ProtectedPaths -CloudRoots $cloudRoots)
    foreach ($cache in $inventory.Caches) {
        if (Test-DedupPathPrefix -Path $StateDirectory -Prefix $cache.CachePath) {
            throw 'SAFETY_ABORT: Keep the recovery journal outside DriveFS caches.'
        }
        foreach ($prefix in $prefixes) {
            if ($prefix -notmatch '^[A-Za-z]:[\\/]|^\\\\') { continue }
            if ((Test-DedupPathPrefix -Path $cache.CachePath -Prefix $prefix -Source Local) -or
                (Test-DedupPathPrefix -Path $prefix -Prefix $cache.CachePath -Source Local)) {
                throw "SAFETY_ABORT: A DriveFS cache intersects protected path '$prefix'."
            }
        }
    }
    Write-Warning 'Confirm Drive for desktop reports all files synced. Offline edits and unsynced uploads can reside in the cache. Active caches will be moved to quarantine for recovery.'
    if (-not $PSCmdlet.ShouldProcess(($inventory.Caches.CachePath -join ', '), 'Move DriveFS caches to reversible quarantine')) {
        $result.Status = 'Skipped'
        $result.DryRun = $true
        return $result
    }

    $gate = Enter-DedupMutation
    $restart = $false
    $processes = @()
    try {
        $processes = @(Get-DedupDriveFsProcess)
        $executable = Find-DedupDriveFsExecutable -Processes $processes -CloudRoots $cloudRoots
        if (-not $executable) { throw 'SAFETY_ABORT: A trusted GoogleDriveFS.exe could not be located for relaunch.' }
        foreach ($process in $processes) {
            if ($process.HasExited) { continue }
            if (-not (Test-DedupDriveFsExecutable -Path $process.MainModule.FileName -CloudRoots $cloudRoots)) {
                throw 'SAFETY_ABORT: An unverified process is using the GoogleDriveFS name.'
            }
        }
        $wal = New-DedupWal -StateDirectory $StateDirectory
        $result.ManifestPath = $wal.Path
        foreach ($process in $processes) {
            if ($process.HasExited) { continue }
            $stopRecord = [ordered]@{
                OperationId = [guid]::NewGuid().ToString()
                Action = 'StopDriveFs'
                SourcePath = $process.MainModule.FileName
                ProcessId = $process.Id
            }
            $restart = $true
            Invoke-DedupJournaledOperation -Wal $wal -Record $stopRecord -Operation {
                if (-not $process.CloseMainWindow() -or -not $process.WaitForExit(30000)) {
                    throw 'SAFETY_ABORT: Drive for desktop declined a clean close. Use Settings > Quit in its system-tray menu before retrying.'
                }
            }
        }
        foreach ($cache in $inventory.Caches) {
            if (Test-DedupDriveFsRunning) { throw 'SAFETY_ABORT: Drive for desktop is running.' }
            $path = $cache.CachePath
            $inode = [DedupMaster.Native.DedupNativeV3]::GetDirectoryInodeKey($path)
            $evidence = Get-DedupTreeEvidence -Path $path -CloudRoots $cloudRoots -ProtectedPaths $prefixes -RejectNamedStreams
            $quarantine = Get-DedupQuarantinePath -Path $path -SessionStamp $wal.SessionStamp
            $parent = [System.IO.Path]::GetDirectoryName($quarantine)
            if (-not (Test-DedupLocalPath -Path $quarantine -CloudRoots $cloudRoots -AllowMissing) -or
                (Test-DedupProtectedPath -Path $quarantine -Source Local -ProtectedPaths $prefixes) -or
                (Test-DedupOccupiedPath -Path $quarantine)) {
                throw "SAFETY_ABORT: Cache quarantine path is unsafe or occupied. $quarantine"
            }
            $record = [ordered]@{
                OperationId = [guid]::NewGuid().ToString()
                Action = 'PurgeDriveFsCache'
                SourcePath = $path
                QuarantinePath = $quarantine
                TreeSha256 = $evidence.Digest
                InodeKey = $inode
                SizeBytes = $evidence.SizeBytes
            }
            Invoke-DedupJournaledOperation -Wal $wal -Record $record -Operation {
                New-DedupSafeDirectory -Path $parent -CloudRoots $cloudRoots
                if ((Test-DedupDriveFsRunning) -or -not (Test-DedupLocalPath -Path $path -CloudRoots $cloudRoots)) {
                    throw 'SAFETY_ABORT: DriveFS activity or unsafe access detected before the cache move.'
                }
                [DedupMaster.Native.DedupNativeV3]::MoveDirectory($path, $quarantine, $inode)
                try {
                    $moved = Get-DedupTreeEvidence -Path $quarantine -CloudRoots $cloudRoots -ProtectedPaths $prefixes -RejectNamedStreams
                    if ($moved.Digest -ne $evidence.Digest -or (Test-DedupDriveFsRunning)) {
                        throw 'Cache contents or DriveFS activity changed during the move.'
                    }
                } catch {
                    $failure = $_.Exception.Message
                    try { [DedupMaster.Native.DedupNativeV3]::MoveDirectory($quarantine, $path, $inode) }
                    catch { throw "SAFETY_ABORT_DRIFT: $failure Cache retained at '$quarantine'. Rollback failed. $($_.Exception.Message)" }
                    throw "SAFETY_ABORT_DRIFT: $failure Cache returned to '$path'."
                }
            }
            $restart = $true
            $result.Quarantined += [pscustomobject]@{ OriginalPath = $path; QuarantinePath = $quarantine; SizeBytes = $evidence.SizeBytes }
        }
        $result.Status = 'Quarantined'
    } catch {
        if ($result.ManifestPath -and [System.IO.File]::Exists([DedupMaster.Native.DedupNativeV3]::LongPath($result.ManifestPath))) {
            throw [InvalidOperationException]::new("DriveFS cache operation stopped. Manifest $($result.ManifestPath). $($_.Exception.Message)", $_.Exception)
        }
        throw
    } finally {
        try {
            foreach ($process in $processes) { $process.Dispose() }
            if ($restart -and -not (Test-DedupDriveFsRunning -CurrentSession)) {
                try {
                    if (-not (Test-DedupDriveFsExecutable -Path $executable -CloudRoots $cloudRoots)) {
                        throw 'The previously verified GoogleDriveFS.exe is no longer available or trusted.'
                    }
                    $startRecord = [ordered]@{
                        OperationId = [guid]::NewGuid().ToString()
                        Action = 'StartDriveFs'
                        SourcePath = $executable
                    }
                    Invoke-DedupJournaledOperation -Wal $wal -Record $startRecord -Operation {
                        Start-Process -FilePath $executable -WindowStyle Hidden
                        $result.RelaunchRequested = $true
                    }
                } catch {
                    $result.RelaunchError = $_.Exception.Message
                    Write-Warning "Drive for desktop relaunch failed. $($result.RelaunchError)"
                }
            }
        } finally {
            $gate.ReleaseMutex()
            $gate.Dispose()
        }
    }
    $result
}
