#Requires -Version 7.4
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandArgumentPassing = 'Standard'
if (!$IsWindows) { throw 'The packaged lab requires Windows and NTFS.' }
$package = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../dist/DedupMasterPro.ps1'))
if (![IO.File]::Exists($package)) { throw 'Build the portable script with scripts/Build-SingleFile.ps1 first.' }
$temporary = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
$volume = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($temporary))
if ($volume.DriveFormat -ne 'NTFS' -or $volume.DriveType -ne 'Fixed') { throw 'TEMP must be on local fixed NTFS.' }
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$clock = [Diagnostics.Stopwatch]::StartNew()
$children = [Collections.Generic.List[object]]::new()
$events = [Collections.Generic.List[Threading.EventWaitHandle]]::new()
$nonce = [guid]::NewGuid().ToString('N')
$sandbox = [IO.Directory]::CreateTempSubdirectory("DedupLab-$nonce-")
$root = $sandbox.FullName

function Assert-LabCondition {
    param([bool]$Condition, [string]$Failure)
    if (!$Condition) { throw "Portable lab assertion failed. $Failure" }
}

# Keep paths and data out of command text. Each process imports only the copied bundle.
function Invoke-LabChild {
    param([string]$Name, [hashtable]$Options, [string]$Culture = 'en-US', [switch]$Writer)
    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh.exe'))
    $start.WorkingDirectory = $root
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    foreach ($variable in 'TEMP','TMP','APPDATA','LOCALAPPDATA','USERPROFILE','HOME') { $start.Environment[$variable] = $root }
    $start.Environment['PSModuleAnalysisCachePath'] = Join-Path $root "modules-$Name"
    $start.Environment['POWERSHELL_TELEMETRY_OPTOUT'] = '1'
    $start.Environment['POWERSHELL_UPDATECHECK'] = 'Off'
    $start.Environment['DEDUP_LAB_OPTIONS'] = ConvertTo-Json -InputObject $Options -Compress
    $start.Environment['DEDUP_LAB_CULTURE'] = $Culture
    $start.Environment['DEDUP_LAB_BARRIER'] = ''
    $ready = $null
    if ($Writer) {
        $eventName = "Local\DedupLab-$nonce-$Name"
        $ready = [Threading.EventWaitHandle]::new($false, 'ManualReset', $eventName)
        $events.Add($ready)
        $start.Environment['DEDUP_LAB_BARRIER'] = $barrier
        $start.Environment['DEDUP_LAB_READY'] = $eventName
    }
    foreach ($argument in '-NoLogo','-NoProfile','-NonInteractive','-Command') { $start.ArgumentList.Add($argument) }
    $start.ArgumentList.Add(@'
$ErrorActionPreference = 'Stop'
if ($env:DEDUP_LAB_MODULES) { $env:PSModulePath = $env:DEDUP_LAB_MODULES }
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false, $true)
[Globalization.CultureInfo]::CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo($env:DEDUP_LAB_CULTURE)
$options = ConvertFrom-Json -InputObject $env:DEDUP_LAB_OPTIONS -AsHashtable
if ($env:DEDUP_LAB_BARRIER) {
    $release = [Threading.EventWaitHandle]::OpenExisting($env:DEDUP_LAB_BARRIER)
    $ready = [Threading.EventWaitHandle]::OpenExisting($env:DEDUP_LAB_READY)
    $null = $ready.Set()
    if (!$release.WaitOne(45000)) { throw 'Writer launch barrier timed out.' }
}
try {
    $response = & .\DedupMasterPro.ps1 @options
    [Console]::WriteLine((ConvertTo-Json -InputObject $response -Compress -Depth 30 -WarningAction Stop))
} catch {
    [Console]::Error.WriteLine(($_.Exception.GetBaseException().GetType().Name + ' ' + $_.FullyQualifiedErrorId + ' ' + $_.Exception.Message))
    [Console]::Error.WriteLine($_.ScriptStackTrace)
    exit 1
}
'@)
    $process = [Diagnostics.Process]::Start($start)
    $child = [pscustomobject]@{
        Name = $Name
        Process = $process
        Ready = $ready
        Deadline = $clock.ElapsedMilliseconds + 120000
        Output = $process.StandardOutput.ReadToEndAsync()
        Diagnostics = $process.StandardError.ReadToEndAsync()
    }
    $children.Add($child)
    return $child
}

function Receive-LabResult {
    param($Child, [string]$ExpectedFailure)
    $remaining = [Math]::Max(0L, $Child.Deadline - $clock.ElapsedMilliseconds)
    if (!$Child.Process.WaitForExit([int]$remaining)) { throw "$($Child.Name) exceeded its 120 second process limit." }
    $stdout = $Child.Output.WaitAsync([TimeSpan]::FromSeconds(5)).GetAwaiter().GetResult()
    $stderr = $Child.Diagnostics.WaitAsync([TimeSpan]::FromSeconds(5)).GetAwaiter().GetResult()
    $code = $Child.Process.ExitCode
    if ($ExpectedFailure -and $code -eq 1 -and $stderr -match $ExpectedFailure -and !$stdout) { return }
    if ($ExpectedFailure -or $code -ne 0 -or $stderr) {
        throw "$($Child.Name) exited $code. Expected failure pattern '$ExpectedFailure'. $($stderr.Substring(0, [Math]::Min(2048, $stderr.Length)))"
    }
    if (!$stdout) { throw "$($Child.Name) returned no result." }
    return ConvertFrom-Json -InputObject $stdout -AsHashtable -NoEnumerate
}

try {
    $bundle = Join-Path $root 'DedupMasterPro.ps1'
    [IO.File]::Copy($package, $bundle)
    $state = Join-Path $root 'state'
    $data = [IO.Directory]::CreateDirectory((Join-Path $root 'sample data')).FullName
    $longFolder = [IO.Directory]::CreateDirectory([IO.Path]::Combine($data, 'sample [literal]', ('r' * 110), ('s' * 110))).FullName
    $keeper = Join-Path $data 'a.bin'
    $peer = Join-Path $longFolder 'peer.bin'
    $last = Join-Path $data 'z.bin'
    $accent = Join-Path $data ("$([char]0xe4).bin")
    $near = Join-Path $data 'middle.bin'
    $buffer = [byte[]]::new(4MB + 17)
    for ($index = 0; $index -lt 256; $index++) { $buffer[$index] = $index }
    for ($size = 256; $size -lt $buffer.Length; $size *= 2) {
        [Array]::Copy($buffer, 0, $buffer, $size, [Math]::Min($size, $buffer.Length - $size))
    }
    $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($buffer))
    foreach ($file in $keeper, $last, $accent) {
        [IO.File]::WriteAllBytes($file, $buffer)
        [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UnixEpoch.AddYears(50))
    }
    # The PowerShell provider can reject a new link whose name exceeds MAX_PATH.
    $initialLink = Join-Path $data 'peer.bin'
    $null = New-Item -ItemType HardLink -Path $initialLink -Target $keeper
    [IO.File]::Move($initialLink, $peer)
    $buffer[2MB] = $buffer[2MB] -bxor 1
    [IO.File]::WriteAllBytes($near, $buffer)
    $nearDigest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($buffer))
    $scope = @{ LocalPaths = @($data); MinSizeMB = 0; StateDirectory = $state }
    $scan = $scope + @{ Mode = 'Scan' }
    $lock = [IO.File]::Open($last, 'Open', 'ReadWrite', 'None')
    try {
        $locked = Receive-LabResult (Invoke-LabChild 'locked' $scan)
        Assert-LabCondition ($locked.DryRun -and $locked.Groups.Count -eq 1 -and $locked.Groups[0].Entries.Count -eq 2 -and
            $last -notin $locked.Groups[0].Entries.FullPath) 'A file held exclusively was reported as verified.'
    } finally { $lock.Dispose() }
    Assert-LabCondition (![IO.Directory]::Exists($state)) 'Dry scan created state.'

    $live = @{ Live = $true; ExecutionToken = 'EXECUTE' }
    $golden = Receive-LabResult (Invoke-LabChild 'golden' ($scan + $live))
    Assert-LabCondition (!$golden.DryRun -and $golden.Groups.Count -eq 1 -and $golden.Groups[0].Entries.Count -eq 3 -and
        $golden.Statistics.ExistingHardlinkPeers -eq 1 -and $golden.Statistics.FullHashes -eq 4) 'Wrong inode, group or full hash counts.'
    $members = $golden.Groups[0].Entries
    foreach ($entry in $members) {
        Assert-LabCondition ($entry.SHA256 -ceq $digest -and $entry.FullPath -in $keeper,$accent,$last) 'Checksum mismatch or false match.'
    }
    $primary = $golden.Groups[0].Survivor
    Assert-LabCondition ($primary.FullPath -eq $keeper -and $primary.LinkCount -eq 2 -and $peer.Length -gt 265 -and
        $peer -in $primary.PeerPaths) 'The long NTFS peer or canonical file was lost.'
    $cache = Join-Path $state 'hash_cache.json'
    $snapshot = Join-Path $state 'last_scan_v3.json'
    $before = (Get-FileHash -LiteralPath $cache,$snapshot).Hash -join ','
    $repeat = Receive-LabResult (Invoke-LabChild 'repeat' $scan)
    Assert-LabCondition ($repeat.DryRun -and $repeat.Statistics.FullCacheHits -eq 4) 'Warm scan missed cached full digests.'
    $auto = $scope + @{ AutoMode = $true; AutoStrategy = 'HardlinkOnly' }
    foreach ($culture in 'en-US','sv-SE') {
        $preview = Receive-LabResult (Invoke-LabChild -Name "plan-$culture" -Options $auto -Culture $culture)
        Assert-LabCondition ($preview.DryRun -and !$preview.PlanPath -and $preview.Plan.Count -eq 2 -and
            $preview.Plan[0].TargetPath -eq $accent -and $preview.Plan[1].TargetPath -eq $last) "Unexpected plan order for $culture."
    }
    $compare = $scope + @{
        AutoMode = $true; AutoStrategy = 'Compare'; ReportFormat = 'Html'
        ExportReport = $true; OutputDir = Join-Path $root 'reports'
    }
    $review = Receive-LabResult (Invoke-LabChild 'compare' $compare)
    Assert-LabCondition ($review.DryRun -and !$review.WalPath -and $review.Comparison.Count -eq 5 -and
        $review.Comparison[0].HardlinkBytes -eq 2 * $buffer.Length -and
        [IO.File]::Exists($review.ComparisonPath)) 'Invalid portable strategy comparison.'
    $html = [IO.File]::ReadAllText($review.ScanReportPath, $utf8)
    Assert-LabCondition ($html.Contains('Duplicate explorer') -and $html.Contains($digest) -and
        !$html.Contains('REPORT_NONCE')) 'Incomplete standalone HTML report.'
    Assert-LabCondition (((Get-FileHash -LiteralPath $cache,$snapshot).Hash -join ',') -ceq $before) 'Preview modified persistent state.'
    foreach ($path in $keeper,$peer,$last,$accent,$near) {
        $expected = if ($path -eq $near) { $nearDigest } else { $digest }
        Assert-LabCondition ((Get-FileHash -LiteralPath $path).Hash -ceq $expected) 'The corpus was modified.'
    }

    $settings = Join-Path $state 'config.json'
    $configure = $live + @{ Mode = 'Configure'; StateDirectory = $state }
    $invalid = @(
        @{ Name = 'encoding'; Bytes = [byte[]](123,34,120,34,58,34,195,40,34,125); Error = 'DecoderFallbackException' }
        @{ Name = 'schema'; Bytes = $utf8.GetBytes('{"ProtectedPaths":{"path":"x"}}'); Error = 'Invalid ProtectedPaths' }
        @{ Name = 'duplicate'; Bytes = $utf8.GetBytes('{"ProtectedPaths":["C:/important"],"ProtectedPaths":[]}'); Error = 'Duplicate configuration key' }
        @{ Name = 'duplicate-case'; Bytes = $utf8.GetBytes('{"ProtectedPaths":["C:/important"],"protectedpaths":[]}'); Error = 'Duplicate configuration key' }
        @{ Name = 'range'; Bytes = $utf8.GetBytes('{"MinSizeMB":-1}'); Error = 'Invalid MinSizeMB' }
        @{ Name = 'truncated'; Bytes = $utf8.GetBytes('{"ExcludedExtensions":["' + ('a' * 1MB)); Error = 'JsonReaderException|ConvertFromJson' }
    )
    foreach ($case in $invalid) {
        [IO.File]::WriteAllBytes($settings, $case.Bytes)
        $expected = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($case.Bytes))
        Receive-LabResult (Invoke-LabChild $case.Name ($configure + @{ MinSizeMB = 2 })) $case.Error
        Assert-LabCondition ((Get-FileHash -LiteralPath $settings).Hash -ceq $expected) "Rejection changed '$($case.Name)' bytes."
    }
    [IO.File]::WriteAllText($settings, '{"protectedpaths":["C:/important"]}', $utf8)
    $barrier = "Local\DedupLab-$nonce-release"
    $release = [Threading.EventWaitHandle]::new($false, 'ManualReset', $barrier)
    $events.Add($release)
    $writers = @(
        Invoke-LabChild 'size' ($configure + @{ MinSizeMB = 3.25 }) -Writer
        Invoke-LabChild 'policy' ($configure + @{ KeepPolicy = 'Oldest' }) -Writer
        Invoke-LabChild 'extension' ($configure + @{ ExcludedExtensions = @('ZZZ') }) -Writer
    )
    foreach ($writer in $writers) {
        if (!$writer.Ready.WaitOne(30000)) { throw "Writer '$($writer.Name)' missed its readiness deadline." }
    }
    $null = $release.Set()
    foreach ($writer in $writers) { $null = Receive-LabResult $writer }
    $merged = ConvertFrom-Json -InputObject ($utf8.GetString([IO.File]::ReadAllBytes($settings))) -AsHashtable
    Assert-LabCondition ($merged.MinSizeMB -eq 3.25 -and $merged.KeepPolicy -ceq 'Oldest' -and
        $merged.ProtectedPaths.Count -eq 1 -and $merged.ProtectedPaths[0] -ceq 'C:/important' -and
        $merged.ExcludedExtensions[0] -ceq '.zzz' -and !$merged.Contains('Live') -and !$merged.Contains('DryRun') -and
        [IO.Directory]::GetFiles($state, '*.tmp').Length -eq 0) 'Concurrent updates were lost or left an incomplete write.'
} finally {
    foreach ($child in $children) {
        try {
            if (!$child.Process.HasExited) {
                $child.Process.Kill($true)
                if (!$child.Process.WaitForExit(5000)) { throw "Could not terminate '$($child.Name)'." }
            }
        } finally { $child.Process.Dispose() }
    }
    foreach ($eventHandle in $events) { $eventHandle.Dispose() }
    $sandbox.Refresh()
    if (![string]::Equals($sandbox.Parent.FullName, $temporary, [StringComparison]::OrdinalIgnoreCase) -or
        !$sandbox.Name.StartsWith("DedupLab-$nonce-", [StringComparison]::Ordinal) -or
        ($sandbox.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Unsafe lab cleanup path '$root'."
    }
    $sandbox.Delete($true)
    if ([IO.Directory]::Exists($root)) { throw "Lab directory '$root' remains after cleanup." }
}
Write-Output ("NTFS portable lab passed. {0} processes, {1} bytes per candidate, {2} cache hits, 2 cultures, {3} malformed inputs, {4} concurrent writers, {5} ms." -f
    $children.Count, $buffer.Length, $repeat.Statistics.FullCacheHits, $invalid.Count, $writers.Count, $clock.ElapsedMilliseconds)
