function Find-DedupRclone {
    param([string[]]$CloudRoots)
    if (!$CloudRoots) { $CloudRoots = @(Get-DedupCloudRoots) }
    foreach ($segment in $env:PATH -split ';') {
        $directory = [Environment]::ExpandEnvironmentVariables($segment.Trim().Trim('"'))
        if (![IO.Path]::IsPathFullyQualified($directory)) { continue }
        try {
            $candidate = [IO.Path]::Combine($directory, 'rclone.exe')
            $safe = Resolve-DedupLocalSafePath -Path $candidate -CloudRoots $CloudRoots
            if ($safe -and [IO.File]::Exists([DedupMaster.Native.DedupNativeV3]::LongPath($safe))) { return $safe }
        } catch { Write-Verbose "Skipping invalid rclone search location '$directory'." }
    }
    throw 'A local rclone.exe on a safe PATH entry is required for Google Drive operations.'
}

function Invoke-DedupRclone {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]] $ArgumentList,
        [string[]] $CloudRoots,
        [ValidateRange(1, 86400)] [int] $TimeoutSeconds = 120,
        [ValidateRange(1, 10)] [int] $Attempts = 3,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None,
        [switch] $StreamJsonArray
    )

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = Find-DedupRclone -CloudRoots $CloudRoots
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.CreateNoWindow = $true
    $startInfo.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false, $true)
    $startInfo.StandardErrorEncoding = $startInfo.StandardOutputEncoding
    foreach ($name in 'RCLONE_LOG_FILE', 'RCLONE_OUTPUT_FILE') { $null = $startInfo.Environment.Remove($name) }
    foreach ($argument in $ArgumentList) { $startInfo.ArgumentList.Add($argument) }
    foreach ($argument in @('--tpslimit', '8', '--low-level-retries', '10', '--retries', [string]$Attempts, '--log-level', 'ERROR', '--rc=false')) {
        $startInfo.ArgumentList.Add($argument)
    }

    $deadline = [System.Threading.CancellationTokenSource]::CreateLinkedTokenSource($CancellationToken)
    $deadline.CancelAfter([TimeSpan]::FromSeconds($TimeoutSeconds))
    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    $started = $false
    try {
        $deadline.Token.ThrowIfCancellationRequested()
        $started = $process.Start()
        if (-not $started) { throw 'Could not start rclone.exe.' }
        $stderrTask = $process.StandardError.ReadToEndAsync($deadline.Token)
        $parseFailure = $null
        if ($StreamJsonArray) {
            try {
                Read-DedupRcloneJsonArray -Reader $process.StandardOutput -CancellationToken $deadline.Token
            } catch [System.OperationCanceledException] {
                throw
            } catch {
                $parseFailure = $_
                # Drain a failed stream so rclone can exit and report its backend error.
                while ($null -ne $process.StandardOutput.ReadLineAsync($deadline.Token).AsTask().GetAwaiter().GetResult()) { }
            }
        } else {
            $stdout = $process.StandardOutput.ReadToEndAsync($deadline.Token).GetAwaiter().GetResult()
        }
        $null = $process.WaitForExitAsync($deadline.Token).GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) {
            throw "rclone $($ArgumentList[0]) failed with exit code $($process.ExitCode): $($stderr.Trim())"
        }
        if ($parseFailure) { throw $parseFailure }
        if (-not $StreamJsonArray) { return $stdout }
    } catch [System.OperationCanceledException] {
        if ($CancellationToken.IsCancellationRequested) { throw 'rclone operation was cancelled.' }
        throw "rclone $($ArgumentList[0]) timed out after $TimeoutSeconds seconds."
    } finally {
        if ($started -and -not $process.HasExited) {
            try {
                # rclone has no interactive console when redirected. Give any visible process a chance to exit.
                if (-not $process.CloseMainWindow() -or -not $process.WaitForExit(2000)) {
                    $process.Kill($true)
                    $null = $process.WaitForExit(2000)
                }
            } catch [System.InvalidOperationException] {
                if (-not $process.HasExited) { throw }
            }
        }
        $process.Dispose()
        $deadline.Dispose()
    }
}

function Read-DedupRcloneJsonArray {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.IO.StreamReader] $Reader,
        [Parameter(Mandatory)] [System.Threading.CancellationToken] $CancellationToken
    )

    # rclone lsjson writes an opening delimiter, one compact object per line, and a closing delimiter.
    $state = 'Open'
    while ($null -ne ($line = $Reader.ReadLineAsync($CancellationToken).AsTask().GetAwaiter().GetResult())) {
        $line = $line.Trim()
        if ($line.Length -eq 0) { continue }
        if ($state -eq 'Open') {
            if ($line -eq '[]') { $state = 'Complete'; continue }
            if ($line -ne '[') { throw 'Expected an rclone lsjson array.' }
            $state = 'First'
            continue
        }
        if ($line -eq ']' -and $state -in 'First', 'Close') { $state = 'Complete'; continue }
        if ($state -notin 'First', 'Next') { throw 'Unexpected content in the rclone lsjson array.' }
        $continues = $line.EndsWith(',', [StringComparison]::Ordinal)
        if ($continues) { $line = $line.Substring(0, $line.Length - 1) }
        ConvertFrom-DedupDriveObject -Json $line
        $state = if ($continues) { 'Next' } else { 'Close' }
    }
    if ($state -ne 'Complete') { throw 'The rclone lsjson array ended before its closing delimiter.' }
}

function Assert-DedupDriveBackend {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [string[]] $CloudRoots,
        [ValidateRange(1, 86400)] [int] $TimeoutSeconds = 120,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    $name = $Path.Split(':', 2)[0]
    if (!(Test-DedupDrivePath $Path)) {
        throw "SAFETY_ABORT: '$name' is not an unambiguous named rclone remote."
    }
    $json = Invoke-DedupRclone -ArgumentList @('listremotes', '--json') -CloudRoots $CloudRoots -CancellationToken $CancellationToken -TimeoutSeconds $TimeoutSeconds
    $remotes = @(ConvertFrom-Json -InputObject $json -AsHashtable -Depth 10)
    $selected = @($remotes | Where-Object { $_.source -eq 'environment' -and $_.name -ieq $name })
    if ($selected.Count -eq 0) { $selected = @($remotes | Where-Object { $_.name -ceq $name }) }
    if ($selected.Count -ne 1 -or $selected[0].type -cne 'drive') {
        throw "SAFETY_ABORT: '$name' must identify a direct Google Drive rclone backend."
    }
}

function ConvertTo-DedupDriveConnectionPath {
    param([Parameter(Mandatory)][string]$Path)

    $normalized = Normalize-DedupPath -Path $Path -Source Drive
    $parts = $normalized.Split(':', 2)
    # Bind the verified backend type and Trash policy to the actual command, even if the profile changes.
    return "$($parts[0]),type=drive,use_trash=true:$($parts[1])"
}

function Get-DedupDriveStat {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [string[]] $CloudRoots,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    $normalized = Normalize-DedupPath -Path $Path -Source Drive
    Assert-DedupDriveBackend -Path $normalized -CloudRoots $CloudRoots -CancellationToken $CancellationToken
    $connectionPath = ConvertTo-DedupDriveConnectionPath -Path $normalized
    $arguments = @('lsjson', $connectionPath, '--stat', '--hash', '--hash-type', 'SHA-256', '--hash-type', 'MD5',
        '--drive-skip-shortcuts=true', '--drive-skip-gdocs=true', '--drive-trashed-only=false')
    $json = Invoke-DedupRclone -ArgumentList $arguments -CloudRoots $CloudRoots -CancellationToken $CancellationToken
    $item = ConvertFrom-DedupDriveObject -Json $json
    $entry = ConvertTo-DedupDriveEntry -Item $item -FullPath $normalized
    if (-not $entry) { throw "SAFETY_ABORT_DRIFT: Drive file lacks a live object ID or server checksum: $normalized" }
    return $entry
}

function Remove-DedupDriveToTrash {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $ExpectedId,
        [string[]] $CloudRoots,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    $normalized = Normalize-DedupPath -Path $Path -Source Drive
    if ($normalized.EndsWith(':', [StringComparison]::Ordinal)) { throw 'SAFETY_ABORT: Drive root is not a file.' }
    if ($PSCmdlet.ShouldProcess($normalized, 'Move Google Drive file to Trash')) {
        Assert-DedupDriveBackend -Path $normalized -CloudRoots $CloudRoots -CancellationToken $CancellationToken
        $connectionPath = ConvertTo-DedupDriveConnectionPath -Path $normalized
        # Drive allows multiple objects with the same name. A successful --stat
        # may select just one of them, so recheck uniqueness before deletefile.
        $separator = $connectionPath.LastIndexOf('/')
        if ($separator -lt 0) { $separator = $connectionPath.IndexOf(':') }
        $folder = $connectionPath.Substring(0, $separator + 1)
        $leaf = $connectionPath.Substring($separator + 1)
        $listing = @('lsjson', $folder, '--max-depth', '1', '--files-only', '--drive-skip-shortcuts=true',
            '--drive-skip-gdocs=true', '--drive-trashed-only=false')
        $check = @{ Names = 0; SameId = $false }
        Invoke-DedupRclone -ArgumentList $listing -CloudRoots $CloudRoots -StreamJsonArray -CancellationToken $CancellationToken | ForEach-Object {
            if ([string]::Equals($_['Path'], $leaf, [StringComparison]::Ordinal)) {
                $check.Names++
                $check.SameId = [string]::Equals($_['ID'], $ExpectedId, [StringComparison]::Ordinal)
            }
        }
        if ($check.Names -ne 1 -or !$check.SameId) {
            throw "SAFETY_ABORT_DRIFT: The Drive target is missing, renamed, replaced or ambiguous: $normalized"
        }
        $arguments = @('deletefile', $connectionPath, '--drive-use-trash=true', '--drive-skip-shortcuts=true',
            '--drive-skip-gdocs=true', '--drive-trashed-only=false', '--dry-run=false', '--interactive=false',
            '--backup-dir=', '--suffix=')
        # A command-level retry could resolve the same name to a different object after a successful request.
        $null = Invoke-DedupRclone -ArgumentList $arguments -CloudRoots $CloudRoots -CancellationToken $CancellationToken -Attempts 1
    }
}
