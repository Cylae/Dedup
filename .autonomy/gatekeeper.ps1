#Requires -Version 7.4
[CmdletBinding()]
param(
    [switch]$Fast,
    [switch]$CleanRoom,
    [switch]$Staged,
    [ValidatePattern('^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})$')][string]$Ref
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandArgumentPassing = 'Standard'
$PSNativeCommandUseErrorActionPreference = $false
if (($Fast -and $CleanRoom) -or ($Staged -and $Ref) -or (($Staged -or $Ref) -and !$Fast)) {
    throw 'Select -CleanRoom, -Fast, -Fast -Staged, or -Fast -Ref <commit>.'
}
$root = [IO.Path]::GetDirectoryName($PSScriptRoot)
$clock = [Diagnostics.Stopwatch]::StartNew()
$utf8 = [Text.UTF8Encoding]::new($false,$true)
$reportPath = Join-Path $PSScriptRoot 'last_report.json'
$report = [ordered]@{
    schema_version = 1; success = $false; started_utc = [DateTime]::UtcNow.ToString('o')
    mode = if ($Fast) { 'fast' } else { 'clean-room' }
    commit = $null; tree = $null; duration_ms = 0; environment = @{}
    steps = [Collections.Generic.List[object]]::new()
    bundle_sha256 = $null; pester = $null
}
$context = @{
    repo = $root; sandbox = $null; snapshot = $null
    log = Join-Path $PSScriptRoot ('logs/' + [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffffffZ'))
    failure = $null; exitCode = 0
}

function Invoke-GateStep {
    param([string]$Name, [scriptblock]$Operation)
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $context.exitCode = 0
    try {
        Write-Output "Running $Name"
        & $Operation
    } catch {
        if (!$context.exitCode) { $context.exitCode = 1 }
        if (!$context.failure) { $context.failure = $Name }
        [IO.File]::WriteAllText((Join-Path $context.log "$Name.error.txt"), $_.Exception.ToString() + [Environment]::NewLine + $_.ScriptStackTrace, $utf8)
        throw
    } finally {
        $report.steps.Add([ordered]@{name=$Name; exit_code=$context.exitCode; duration_ms=$timer.ElapsedMilliseconds})
    }
}

function Invoke-GateGit {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $value = & git -C $root @Arguments
    if ($LASTEXITCODE) { throw "Git $($Arguments[0]) failed with exit $LASTEXITCODE." }
    $value
}

function Initialize-GateEnvironment {
    if (!$IsWindows) { throw 'The verification gate requires Windows NTFS and PowerShell 7.4+.' }
    $report.commit = Invoke-GateGit @('rev-parse','--verify',(($Ref ? $Ref : 'HEAD') + '^{commit}'))
    $report.tree = if ($Staged) { Invoke-GateGit @('write-tree') }
        elseif (!$Fast -or $Ref) { Invoke-GateGit @('rev-parse',($report.commit + '^{tree}')) }
    if (!$Fast -and (Invoke-GateGit @('status','--porcelain','--untracked-files=normal'))) {
        throw 'Cold verification requires a clean working tree. Commit or isolate the pending changes first.'
    }
    $context.sandbox = [IO.Directory]::CreateTempSubdirectory('DmpGate-').FullName
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($context.sandbox))
    if ($drive.DriveFormat -ne 'NTFS' -or $drive.DriveType -ne 'Fixed') { throw 'TEMP must be on fixed NTFS.' }
    $tools = [ordered]@{ Pester='5.9.2'; PSScriptAnalyzer='1.25.0' }
    $modules = Join-Path $context.sandbox 'modules'
    foreach ($tool in $tools.Keys) {
        $pin = $tools[$tool]
        $source = Get-Module -ListAvailable -Name $tool |
            Where-Object { $_.Version -eq [version]$pin } | Select-Object -First 1
        if (!$source) { throw "Missing $tool $pin. Install the pinned version documented in README.md." }
        $folder = Join-Path $modules $tool
        [void][IO.Directory]::CreateDirectory($folder)
        Copy-Item -LiteralPath $source.ModuleBase -Destination (Join-Path $folder $pin) -Recurse -Force
    }
    $context.modulePath = $modules, (Join-Path $PSHOME 'Modules'),
        (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\Modules') -join ';'
    $compiler = 'Microsoft.NET\Framework64\v4.0.30319\csc.exe','Microsoft.NET\Framework\v4.0.30319\csc.exe' |
        Where-Object { [IO.File]::Exists((Join-Path $env:WINDIR $_)) } | Select-Object -First 1
    if (!$compiler -or ![IO.File]::Exists((Join-Path ([Environment]::SystemDirectory) 'Robocopy.exe'))) {
        throw 'The .NET Framework compiler and Robocopy are required.'
    }
    $report.environment = [ordered]@{
        os = [Environment]::OSVersion.Version.ToString(); pwsh = $PSVersionTable.PSVersion.ToString()
        filesystem = $drive.DriveFormat; modules = $tools; isolation = 'Windows process and temporary NTFS directory'
        elevated = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
        guest_tools = @(foreach ($command in 'WindowsSandbox.exe','Get-VM','qemu-system-x86_64.exe','docker.exe','podman.exe') {
            if (Get-Command $command -ErrorAction SilentlyContinue) { $command }
        })
    }
}

function Expand-GateTree {
    $archive = Join-Path $context.sandbox 'tree.zip'
    $context.repo = Join-Path $context.sandbox 'source'
    Invoke-GateGit @('archive','--format=zip', "--output=$archive", $report.tree)
    [IO.Compression.ZipFile]::ExtractToDirectory($archive, $context.repo)
    foreach ($relative in 'dist','TestResults','.autonomy/logs','.autonomy/cache') {
        if (Test-Path -LiteralPath (Join-Path $context.repo $relative)) {
            throw "Generated artifacts in the source snapshot: $relative"
        }
    }
    Write-Output "Isolated Git tree $($report.tree)"
}

function Get-GateFailureLocation {
    param([string]$Log, [string]$Repository)

    # Keep raw exception text, inventory and absolute paths in the private logs.
    # Emit only stack locations belonging to PowerShell files in this checkout.
    $prefix = [regex]::Escape([IO.Path]::TrimEndingDirectorySeparator($Repository))
    $pattern = '(?im)^[ \t]*at [^\r\n]*?' + $prefix +
        '[\\/](?<file>(?:tests|src)(?:[\\/][a-z0-9_.-]+)*[\\/][a-z0-9_.-]+\.ps1):(?<line>[0-9]{1,6})[ \t]*\r?$'
    $locations = foreach ($hit in [regex]::Matches($Log, $pattern)) {
        $relative = $hit.Groups['file'].Value.Replace('\', '/')
        if ($relative -match '(^|/)\.\.?/' -or ![IO.File]::Exists((Join-Path $Repository $relative))) { continue }
        'Pester location {0}:{1}' -f $relative, $hit.Groups['line'].Value
    }
    $locations | Select-Object -Unique -First 30
}

function Invoke-GateProcess {
    param([string]$Stage, [int]$TimeoutSeconds)
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = Join-Path $PSHOME 'pwsh.exe'
    $start.WorkingDirectory = $context.repo
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    foreach ($argument in '-NoLogo','-NoProfile','-NonInteractive','-File',(Join-Path $context.repo '.autonomy/Run-Stage.ps1'),'-Stage',$Stage) {
        $start.ArgumentList.Add($argument)
    }
    $start.Environment.Clear()
    foreach ($key in 'SystemRoot','windir','ComSpec','PATHEXT','SystemDrive','ProgramFiles','ProgramFiles(x86)',
            'ProgramW6432','ProgramData','ALLUSERSPROFILE','PROCESSOR_ARCHITECTURE','NUMBER_OF_PROCESSORS','USERNAME','USERDOMAIN','COMPUTERNAME') {
        $value = [Environment]::GetEnvironmentVariable($key)
        if ($value) { $start.Environment[$key] = $value }
    }
    $work = Join-Path $context.sandbox $Stage
    foreach ($name in 'TEMP','TMP','APPDATA','LOCALAPPDATA','USERPROFILE','HOME') {
        $path = Join-Path $work $(if ($name -eq 'TMP') { 'TEMP' } else { $name })
        [void][IO.Directory]::CreateDirectory($path)
        $start.Environment[$name] = $path
    }
    $start.Environment['PATH'] = $PSHOME, [Environment]::SystemDirectory, $env:WINDIR,
        (Join-Path ([Environment]::SystemDirectory) 'Wbem'), (Split-Path -Parent (Get-Command git.exe).Source) -join ';'
    $start.Environment['PSModulePath'] = $context.modulePath
    $start.Environment['DEDUP_LAB_MODULES'] = $context.modulePath
    $start.Environment['POWERSHELL_TELEMETRY_OPTOUT'] = '1'
    $start.Environment['POWERSHELL_UPDATECHECK'] = 'Off'
    $start.Environment['DOTNET_CLI_TELEMETRY_OPTOUT'] = '1'
    $start.Environment['NO_COLOR'] = '1'
    $process = [Diagnostics.Process]::Start($start)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $timeout = !$process.WaitForExit($TimeoutSeconds * 1000)
        if ($timeout) { $process.Kill($true); [void]$process.WaitForExit(10000) }
        $context.exitCode = if ($timeout) { 124 } else { $process.ExitCode }
        $output = $stdout.WaitAsync([TimeSpan]::FromSeconds(10)).GetAwaiter().GetResult()
        $errors = $stderr.WaitAsync([TimeSpan]::FromSeconds(10)).GetAwaiter().GetResult()
        [IO.File]::WriteAllText((Join-Path $context.log "$Stage.stdout.txt"), $output, $utf8)
        [IO.File]::WriteAllText((Join-Path $context.log "$Stage.stderr.txt"), $errors, $utf8)
        if ($Stage -eq 'pester' -and $output -match 'Pester 5\.9\.2: (\d+) passed, (\d+) failed, (\d+) skipped\.') {
            $report.pester = [ordered]@{passed=[int]$Matches[1];failed=[int]$Matches[2];skipped=[int]$Matches[3]}
        }
        if ($context.exitCode -or $errors.Trim()) {
            if ($Stage -eq 'pester') {
                Get-GateFailureLocation -Log $output -Repository $context.repo
            }
            throw "$Stage exited with $($context.exitCode). Inspect the private log directory $($context.log)."
        }
        if ($Stage -eq 'build') {
            if ($output -notmatch 'Repeated build SHA-256: ([0-9A-F]{64})') { throw 'No standalone digest.' }
            $report.bundle_sha256 = $Matches[1]
        }
        if ($Stage -eq 'pester') {
            if (!$report.pester -or !$report.pester.passed -or $report.pester.failed -or $report.pester.skipped -or
                $output -notmatch 'Inconclusive: 0, NotRun: 0') { throw 'Incomplete Pester evidence.' }
            Write-Output (($output.Trim() -split '\r?\n' | Select-Object -Last 3) -join [Environment]::NewLine)
        } else { Write-Output $output.Trim() }
    } finally {
        if (!$process.HasExited) { $process.Kill($true) }
        $process.Dispose()
    }
}

function Clear-GateSandbox {
    if (!$context.sandbox) { return }
    $temporary = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
    $path = [IO.Path]::GetFullPath($context.sandbox)
    if (![string]::Equals([IO.Path]::GetDirectoryName($path), $temporary, [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetFileName($path) -notmatch '^DmpGate-[a-zA-Z0-9._-]+$' -or
        ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Refusing to remove an unrecognized lab directory.'
    }
    Remove-Item -LiteralPath $path -Recurse -Force
    if ([IO.Directory]::Exists($path)) { throw 'Lab directory still present.' }
}

[void][IO.Directory]::CreateDirectory($context.log)
$failure = $null
try {
    Invoke-GateStep environment { Initialize-GateEnvironment }
    if ($report.tree) { Invoke-GateStep archive { Expand-GateTree } }
    Invoke-GateStep build { Invoke-GateProcess build 90 }
    Invoke-GateStep static { Invoke-GateProcess static 240 }
    Invoke-GateStep contracts { Invoke-GateProcess contracts 120 }
    if (!$Fast) {
        Invoke-GateStep lab { Invoke-GateProcess lab 240 }
        Invoke-GateStep pester { Invoke-GateProcess pester 600 }
        if ($report.commit -ne (Invoke-GateGit @('rev-parse','HEAD')) -or
            (Invoke-GateGit @('status','--porcelain','--untracked-files=normal'))) {
            $context.failure = 'source-drift'
            throw 'The source checkout changed while the gate was running.'
        }
    }
} catch { $failure = $_ }
finally {
    try { Invoke-GateStep teardown { Clear-GateSandbox } }
    catch { if (!$failure) { $failure = $_ } }
    $report.duration_ms = $clock.ElapsedMilliseconds
    $report.success = !$failure
    $json = ConvertTo-Json -InputObject $report -Depth 12 -WarningAction Stop
    [IO.File]::WriteAllText((Join-Path $context.log 'report.json'), $json + [char]10, $utf8)
    $publication = "$reportPath.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($publication, $json + [char]10, $utf8)
    [IO.File]::Move($publication, $reportPath, $true)
}
if ($failure) {
    $mode = if ($Fast) { '--fast' } else { '--clean-room' }
    & (Join-Path $PSScriptRoot 'Checkpoint.ps1') -Failure $context.failure -Acceptance "bash .autonomy/gatekeeper $mode"
    throw $failure
}
"Gate $($report.mode) passed in $($report.duration_ms) ms."
