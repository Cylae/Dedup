#Requires -Version 7.4
using namespace System.Management.Automation
using namespace System.Management.Automation.Language

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandArgumentPassing = 'Standard'
$root = [IO.Path]::GetDirectoryName($PSScriptRoot)
$utf8 = [Text.UTF8Encoding]::new($false, $true)

function Assert-Contract {
    param([bool]$Condition, [string]$Name)
    if (!$Condition) { throw "Contract failed: $Name" }
}

function Test-TaskGraph {
    $backlog = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'backlog.json') -Raw | ConvertFrom-Json -AsHashtable
    $state = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'state.json') -Raw | ConvertFrom-Json -AsHashtable
    Assert-Contract ($backlog.schema_version -eq 1 -and $backlog.tasks -is [array] -and $backlog.tasks.Count -gt 0) 'task graph v1'
    Assert-Contract ($state.schema_version -eq 1 -and $state.phase -and $state.branch -and
        $state.baseline_commit -cmatch '^[0-9a-f]{40}$' -and $state.assignments.Count) 'state v1'
    $tasks = @{}
    foreach ($task in $backlog.tasks) {
        Assert-Contract ($task.id -cmatch '^[a-z0-9-]+$' -and $task.title -and $task.owner_agent -and
            $task.acceptance_cmd -and $task.depends_on -is [array] -and $task.retries -is [long] -and
            $task.retries -ge 0 -and $task.status -cin 'PENDING','IN_PROGRESS','BLOCKED','FAILED','VERIFIED') 'task metadata'
        $tasks.Add($task.id, $task)
    }
    $resolved = @{}
    while ($resolved.Count -lt $tasks.Count) {
        $prior = $resolved.Count
        foreach ($task in $tasks.Values) {
            if ($resolved.ContainsKey($task.id)) { continue }
            $ready = $true
            foreach ($dependency in $task.depends_on) {
                Assert-Contract ($tasks.ContainsKey($dependency)) "unknown dependency of $($task.id)"
                if (!$resolved.ContainsKey($dependency)) { $ready = $false; break }
            }
            if (!$ready) { continue }
            if ($task.status -ceq 'VERIFIED') {
                Assert-Contract ($task.reviewer -and $task.reviewer -ne $task.owner_agent -and $task.evidence) "independent review of $($task.id)"
                foreach ($dependency in $task.depends_on) {
                    Assert-Contract ($tasks[$dependency].status -ceq 'VERIFIED') "unverified prerequisite of $($task.id)"
                }
            }
            $resolved.Add($task.id, $true)
        }
        Assert-Contract ($resolved.Count -gt $prior) 'task dependency cycle'
    }
    return $tasks.Count
}

function Get-ContractFile {
    # Git is intentionally unnecessary in an exported lab tree. Do not follow links
    # or open offline/recall placeholders in a working checkout.
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($root)
    while ($pending.Count) {
        foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($pending.Pop())) {
            $name = [IO.Path]::GetRelativePath($root, $path).Replace('\','/')
            if ($name -in '.git','.autonomy/logs','.autonomy/cache','.autonomy/last_report.json','dist','TestResults') { continue }
            $attributes = [IO.File]::GetAttributes($path)
            if ($attributes -band 0x00441400) { throw "Unsafe contract input: $name" }
            if ($attributes -band [IO.FileAttributes]::Directory) { $pending.Push($path) } else { $name }
        }
    }
}

# Report only the detector name and relative filename. Do not print the matching text.
$detectors = @{
    PrivateKey = '-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----'
    ServiceToken = '\b(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,}|AIza[\w-]{35}|ya29\.[\w.-]{20,}|(?:AKIA|ASIA)[A-Z0-9]{16}|sk-(?:proj-)?[\w-]{24,}|xox[baprs]-[\w-]{20,})'
    Credential = '(?i)\b(?:password|passwd|api[_-]?key|client[_-]?secret|access[_-]?token|refresh[_-]?token|secret[_-]?key|token|secret)["'']?\s*[:=]\s*["'']?[a-z0-9_./+=~:-]{12,}'
    Authorization = '(?i)\b(?:Bearer\s+[\w./+=~-]{16,}|https?://[^/\s:]+:[^/\s@]+@)'
}
Assert-Contract (('ghp_' + ('x' * 36)) -cmatch $detectors.ServiceToken) 'token detector control'
Assert-Contract (('client_secret' + '="this-is-a-test-value"') -cmatch $detectors.Credential) 'literal credential detector control'
Assert-Contract (('-----BEGIN ' + 'PRIVATE KEY-----') -cmatch $detectors.PrivateKey) 'private key detector control'
Assert-Contract (('Bearer ' + ('x' * 24)) -cmatch $detectors.Authorization) 'authorization detector control'

$files = @(Get-ContractFile)
foreach ($file in $files) {
    if ($file -match '(?i)(^|/)(?:\.env(?:\..*)?|rclone\.conf|id_rsa|id_ed25519)$|\.(?:pfx|p12|kdbx|key)$') {
        throw "Credential file requires removal: $file"
    }
    if ($file -match '(?i)\.(?:exe|dll|nupkg|csproj|msi|ps1xml)$|(?:^|/)(?:packages\.config|package\.json|requirements\.txt)$') {
        throw "Unreviewed dependency: $file"
    }
    $text = $utf8.GetString([IO.File]::ReadAllBytes((Join-Path $root $file)))
    foreach ($rule in $detectors.Keys) {
        if ($text -cmatch $detectors[$rule]) { throw "Potential $rule in $file (value redacted)." }
    }
    if ($file.EndsWith('.cs')) {
        foreach ($import in [regex]::Matches($text, '\b(?:DllImport|LibraryImport)(?:Attribute)?\s*\(\s*([^,)]+)')) {
            Assert-Contract ($import.Groups[1].Value -in '"kernel32.dll"','"advapi32.dll"','"shell32.dll"') "native dependency in $file"
        }
    }
    if ($file -notmatch '\.ps(?:1|m1|d1)$') { continue }
    $errors = $null
    $ast = [Parser]::ParseInput($text, [ref]$null, [ref]$errors)
    Assert-Contract (!$errors.Count) "parse $file"
    if ($ast.ScriptRequirements) {
        Assert-Contract (!$ast.ScriptRequirements.RequiredModules.Count -and !$ast.ScriptRequirements.RequiredAssemblies.Count) "implicit dependencies in $file"
    }
    foreach ($command in $ast.FindAll({ param($node) $node -is [CommandAst] }, $true)) {
        $name = [string]$command.GetCommandName()
        $name = $name.Split('\')[-1]
        if ($name -in 'Install-Module','Install-PSResource','Install-Package','Save-Module','Save-PSResource',
            'Invoke-WebRequest','Invoke-RestMethod','Invoke-Expression','iex','iwr','irm') {
            throw "Unexpected installer, network call or dynamic execution in $file at line $($command.Extent.StartLineNumber)."
        }
        if ($file.StartsWith('src/') -and $name -in 'Add-Type','Import-Module','ipmo') { throw "Unreviewed runtime dependency in $file" }
        if ($name -in 'It','Describe','Context','Set-ItResult') {
            foreach ($element in $command.CommandElements) {
                if ($element -is [CommandParameterAst] -and $element.ParameterName -in 'Skip','Skipped','Pending','Focus','Inconclusive') {
                    throw "Disabled or filtered test in $file at line $($command.Extent.StartLineNumber)."
                }
            }
        }
    }
}

$pins = @{ Pester = '5.9.2'; PSScriptAnalyzer = '1.25.0' }
$gate = [Parser]::ParseFile((Join-Path $PSScriptRoot 'gatekeeper.ps1'), [ref]$null, [ref]$null)
$toolAssignment = $gate.Find({ param($node)
    $node -is [AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$tools'
}, $true)
$gatePins = $toolAssignment.Right.Find({ param($node) $node -is [HashtableAst] }, $true).SafeGetValue()
Assert-Contract ($gatePins.Count -eq $pins.Count) 'gate dependency count'
$actions = @{
    'actions/checkout' = '3d3c42e5aac5ba805825da76410c181273ba90b1'
    'actions/upload-artifact' = 'cf430e030ddbb5b0abf93d22962f4752f3646cd9'
}
$workflow = '.github/workflows/windows-verification.yml'
$workflowFiles = @($files | Where-Object { $_ -match '^\.github/workflows/.*\.ya?ml$' })
Assert-Contract ($workflowFiles.Count -eq 1 -and $workflowFiles[0] -ceq $workflow) 'reviewed workflow inventory'
$yaml = [IO.File]::ReadAllText((Join-Path $root $workflow), $utf8)
$steps = [regex]::Matches($yaml, '(?m)^\s*(?:-\s*)?uses:\s*(\S+)')
Assert-Contract ($steps.Count -eq $actions.Count) 'reviewed action count'
foreach ($action in $actions.Keys) {
    $reference = "$action@$($actions[$action])"
    Assert-Contract (@($steps | Where-Object { $_.Groups[1].Value -ceq $reference }).Count -eq 1) "pinned $action"
}
Assert-Contract ([regex]::Matches($yaml, '(?im)^\s*Install-(?:PSResource|Module)\b').Count -eq $pins.Count) 'tooling install count'
foreach ($tool in $pins.Keys) {
    $version = $pins[$tool]
    Assert-Contract ($gatePins[$tool] -ceq $version) "pinned $tool in gate"
    $line = "Install-PSResource -Name $tool -Version $version -Repository PSGallery -Scope CurrentUser -TrustRepository"
    Assert-Contract ($yaml -cmatch ('(?m)^\s*' + [regex]::Escape($line) + '\s*$')) "pinned $tool in CI"
    $available = @(Get-Module -ListAvailable -Name $tool | Where-Object { $_.Version -eq [version]$version })
    Assert-Contract ($available.Count -gt 0) "$tool $version available locally"
}
$taskCount = Test-TaskGraph

$surface = @{
    'Invoke-DedupMaster' = 'Mode AutoMode AutoStrategy Live ExecutionToken MinSizeMB LocalPaths DriveRemote ProtectedPaths ExcludedExtensions CustomCloudExclusions KeepPolicy LocalDeleteMode ExportReport IncludeEmpty AllowPeerRemoval OutputDir StateDirectory Source Destination ManifestPath OperationId CacheRoot RestorePath DriveTimeoutSeconds ReportFormat'
    'Invoke-DedupScan' = 'LocalPaths DriveRemote MinSizeMB IncludeEmpty ProtectedPaths ExcludedExtensions CustomCloudExclusions KeepPolicy OutputDir ExportReport Live ExecutionToken StateDirectory DriveTimeoutSeconds CancellationToken ReportFormat'
    'Invoke-DedupAutoPilot' = 'Scan AutoStrategy LocalPaths DriveRemote MinSizeMB IncludeEmpty KeepPolicy LocalDeleteMode ProtectedPaths ExcludedExtensions CustomCloudExclusions ExportReport OutputDir StateDirectory AllowPeerRemoval Live ExecutionToken DriveTimeoutSeconds ReportFormat'
    'Restore-DedupQuarantine' = 'ManifestPath OperationId StateDirectory CustomCloudExclusions List Live ExecutionToken RestorePath'
    'Invoke-StorageAudit' = 'OutputDir StateDirectory Config CustomCloudExclusions'
    'Invoke-SafeFolderMigration' = 'SourcePath DestinationPath ProtectedPaths CustomCloudExclusions StateDirectory LocalDeleteMode Live ExecutionToken'
    'Invoke-DriveFsCacheTool' = 'Live ExecutionToken CacheRoot StateDirectory Config CustomCloudExclusions ProtectedPaths'
}
$manifestPath = Join-Path $root 'DedupMasterPro.psd1'
$manifest = Import-PowerShellDataFile -LiteralPath $manifestPath
$keys = 'RootModule ModuleVersion GUID Author Description PowerShellVersion CompatiblePSEditions FunctionsToExport CmdletsToExport VariablesToExport AliasesToExport PrivateData'
Assert-Contract (!(Compare-Object ($keys.Split(' ')) @($manifest.Keys) -CaseSensitive)) 'reviewed manifest keys and dependency surface'
Assert-Contract ($manifest.RootModule -ceq 'DedupMasterPro.psm1' -and $manifest.ModuleVersion -ceq '3.1.0' -and
    $manifest.GUID -eq '45e58204-7d59-42be-9c2a-aad872af48ad' -and $manifest.PowerShellVersion -eq '7.4' -and
    ($manifest.CompatiblePSEditions -join ',') -ceq 'Core') 'module identity and runtime'
Assert-Contract (!$manifest.CmdletsToExport.Count -and !$manifest.VariablesToExport.Count -and !$manifest.AliasesToExport.Count -and
    !(Compare-Object @($surface.Keys) $manifest.FunctionsToExport -CaseSensitive)) 'manifest public API'
$module = Import-Module -Name $manifestPath -Force -PassThru
Assert-Contract (!(Compare-Object @($surface.Keys) @($module.ExportedCommands.Keys) -CaseSensitive)) 'loaded public API'
$cli = Get-Command -Name (Join-Path $root 'DedupMaster.ps1') -CommandType ExternalScript
$sets = @{
    Mode = 'Menu Scan Audit Auto Restore Migrate DriveFS Configure'
    AutoStrategy = 'HardlinkOnly SmartQuarantine SmartTrash QuarantineOnly TrashOnly AuditOnly Compare'
    KeepPolicy = 'Newest Oldest LocalFirst DriveFirst ShortestPath'
    LocalDeleteMode = 'Quarantine RecycleBin'
    ReportFormat = 'Json Csv Html'
}
$aliases = @{ Source = 'SourcePath'; Destination = 'DestinationPath'; ManifestPath = 'Manifest'; OperationId = 'OperationIds' }
$types = @{
    MinSizeMB = [double]; DriveTimeoutSeconds = [int]; OperationId = [guid[]]; CancellationToken = [Threading.CancellationToken]
    Config = [Collections.IDictionary]; Scan = [object]
}
foreach ($key in 'AutoMode','Live','ExportReport','IncludeEmpty','AllowPeerRemoval','List') { $types[$key] = [switch] }
foreach ($key in 'LocalPaths','ProtectedPaths','ExcludedExtensions','CustomCloudExclusions') { $types[$key] = [string[]] }
$defaults = @{
    'Invoke-DedupMaster.Mode' = "'Menu'"
    'Invoke-DedupAutoPilot.AutoStrategy' = "'AuditOnly'"
    'Invoke-SafeFolderMigration.LocalDeleteMode' = "'Quarantine'"
    'Invoke-DedupScan.ReportFormat' = "'Json'"
    'Invoke-DedupScan.DriveTimeoutSeconds' = '3600'
    'Invoke-DedupScan.CancellationToken' = '[System.Threading.CancellationToken]::None'
}
foreach ($command in @($module.ExportedCommands.Values) + $cli) {
    $method = $command.Name
    if ($command -eq $cli) {
        $parameters = $cli.ScriptBlock.Ast.ParamBlock.Parameters
        $method = 'Invoke-DedupMaster'
    } else {
        $parameters = $command.ScriptBlock.Ast.Body.ParamBlock.Parameters
    }
    $names = @($parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
    Assert-Contract (($names -join ' ') -ceq $surface[$method]) "parameter order and names on $($command.Name)"
    Assert-Contract ($command.Parameters['WhatIf'] -and $command.Parameters['Confirm']) "ShouldProcess on $($command.Name)"
    foreach ($parameter in $parameters) {
        $key = $parameter.Name.VariablePath.UserPath
        $info = $command.Parameters[$key]
        $label = "$method.$key"
        $type = $types[$key] ?? [string]
        if ($label -eq 'Invoke-DriveFsCacheTool.CacheRoot') { $type = [string[]] }
        Assert-Contract ($info.ParameterType -eq $type) "type of $label"
        $default = if ($parameter.DefaultValue) { $parameter.DefaultValue.Extent.Text } else { '' }
        Assert-Contract ($default -ceq [string]$defaults[$label]) "default for $label"
        $alias = ''
        if ($method -eq 'Invoke-DedupMaster') { $alias = [string]$aliases[$key] }
        if ($label -eq 'Invoke-DedupAutoPilot.AutoStrategy') { $alias = 'Strategy' }
        if ($key -in 'SourcePath','DestinationPath') { $alias = $key.Replace('Path','') }
        Assert-Contract (($info.Aliases -join ' ') -ceq $alias) "alias for $label"
        $mandatory = @($info.Attributes | Where-Object { $_ -is [ParameterAttribute] -and $_.Mandatory })
        Assert-Contract (($mandatory.Count -gt 0) -eq ($key -in 'SourcePath','DestinationPath')) "mandatory flag on $label"
        if ($sets.ContainsKey($key)) {
            $values = $sets[$key]
            if ($key -eq 'LocalDeleteMode' -and $method -ne 'Invoke-DedupMaster') {
                $values = 'Quarantine SameDriveQuarantine RecycleBin'
            }
            $validation = $info.Attributes | Where-Object { $_ -is [ValidateSetAttribute] }
            Assert-Contract (($validation.ValidValues -join ' ') -ceq $values) "accepted values for $label"
        }
        if ($key -in 'MinSizeMB','DriveTimeoutSeconds') {
            $range = $info.Attributes | Where-Object { $_ -is [ValidateRangeAttribute] }
            $bounds = if ($key -eq 'MinSizeMB') { '0 8796093022207' } else { '1 86400' }
            Assert-Contract ("$($range.MinRange) $($range.MaxRange)" -ceq $bounds) "bounds on $label"
        }
    }
}

# Check the actual object producers, without running a hardware audit or writing a journal.
function Assert-ObjectShape {
    param([string]$FunctionName, [string]$Fields, [int]$Version)
    $command = & $module { param($Name) Get-Command $Name -CommandType Function } $FunctionName
    $tables = $command.ScriptBlock.Ast.FindAll({ param($node) $node -is [HashtableAst] }, $true)
    foreach ($table in $tables) {
        $members = @($table.KeyValuePairs | ForEach-Object { $_.Item1.Value })
        if (($members -join ' ') -cne $Fields) { continue }
        if ($Version) {
            $value = $table.KeyValuePairs | Where-Object { $_.Item1.Value -ceq 'SchemaVersion' }
            Assert-Contract ($value.Item2.Extent.Text -ceq [string]$Version) "$FunctionName schema version"
        }
        return
    }
    throw "Contract failed: field names or order in $FunctionName."
}
$shapes = @{
    'Get-DedupConfig' = 'MinSizeMB KeepPolicy LocalDeleteMode ProtectedPaths ExcludedExtensions CustomCloudExclusions'
    'Invoke-DedupScan' = 'SchemaVersion CreatedAtUtc DryRun KeepPolicy ProtectedPaths CloudRoots Groups Statistics ReportPath'
    'Invoke-StorageAudit' = 'SchemaVersion System Topology Smart Devices VolumeServices Overhead Level1Roots'
    'Save-DedupHashCache' = 'SchemaVersion Entries'
    'Add-DedupWalRecord' = 'SchemaVersion TimestampUtc'
    'Invoke-DedupActionBatch' = 'OperationId Action SourcePath TargetPath SurvivorPath QuarantinePath BackupPath SizeBytes SHA256 MD5 InodeKey DriveId FallbackReason'
    'ConvertTo-DedupPlanRow' = 'GroupId Action TargetSource TargetPath SurvivorSource SurvivorPath SizeBytes PeerCount PotentialReclaimableBytes HardlinkReclaimableLogicalBytes'
    'ConvertTo-DedupGroup' = 'Id Kind Entries Survivor SizeBytes RecoverableBytes PotentialLocalBytes PotentialDriveBytes'
    'Get-DedupInodeGroup' = 'Source FullPath SizeBytes ModifiedUtc LastWriteTimeUtcTicks ChangeTime MD5 SHA256 QuickHash DriveId InodeKey PeerPaths InScopePeerPaths LinkCount IsProtected IsPeerGraphComplete VolumeSerialNumber FileSystem VolumeRoot Deleted'
    'ConvertTo-DedupDriveEntry' = 'Source FullPath SizeBytes ModifiedUtc LastWriteTimeUtcTicks MD5 SHA256 QuickHash DriveId InodeKey PeerPaths InScopePeerPaths LinkCount IsProtected IsPeerGraphComplete VolumeSerialNumber FileSystem VolumeRoot Deleted'
}
$versions = @{ 'Invoke-DedupScan' = 3; 'Invoke-StorageAudit' = 3; 'Save-DedupHashCache' = 2; 'Add-DedupWalRecord' = 1 }
foreach ($functionName in $shapes.Keys) {
    Assert-ObjectShape -FunctionName $functionName -Fields $shapes[$functionName] -Version $versions[$functionName]
}

# Inspect the actual command arrays. Conditional retries, drift and subprocess
# exit handling are additionally exercised via the executable Pester peer.
function Assert-ArgumentVector {
    param([string]$FunctionName, [string]$Expected)
    $command = & $module { param($Name) Get-Command $Name -CommandType Function } $FunctionName
    $vectors = $command.ScriptBlock.Ast.FindAll({ param($node) $node -is [ArrayLiteralAst] }, $true)
    $matching = 0
    foreach ($vector in $vectors) {
        $items = foreach ($element in $vector.Elements) {
            if ($element -is [StringConstantExpressionAst]) { $element.Value } else { $element.Extent.Text }
        }
        if (($items -join ' ') -ceq $Expected) { $matching++ }
    }
    Assert-Contract ($matching -eq 1) "Drive arguments in $FunctionName"
}
$driveFlags = '--drive-skip-shortcuts=true --drive-skip-gdocs=true --drive-trashed-only=false'
$digests = '--hash --hash-type SHA-256 --hash-type MD5 ' + $driveFlags
Assert-ArgumentVector Get-DedupDriveInventory ('lsjson $connectionPath --recursive --files-only --fast-list ' + $digests)
Assert-ArgumentVector Get-DedupDriveStat ('lsjson $connectionPath --stat ' + $digests)
Assert-ArgumentVector Remove-DedupDriveToTrash ('lsjson $folder --max-depth 1 --files-only ' + $driveFlags)
Assert-ArgumentVector Remove-DedupDriveToTrash ('deletefile $connectionPath --drive-use-trash=true ' + $driveFlags +
    ' --dry-run=false --interactive=false --backup-dir= --suffix=')
Assert-ArgumentVector Invoke-DedupRclone '--tpslimit 8 --low-level-retries 10 --retries [string]$Attempts --log-level ERROR --rc=false'

& $module {
    $record = '{"Path":"file","ID":"one","Size":4,"IsDir":false,"ModTime":"2026-01-02T03:04:05Z","Hashes":{"md5":"51037a4a37730f52c8732586d3aaa316"}}'
    $raw = ConvertFrom-DedupDriveObject -Json $record
    $entry = ConvertTo-DedupDriveEntry -Item $raw -FullPath 'example:file'
    if ($entry.Source -cne 'Drive' -or $entry.DriveId -cne 'one' -or $entry.SizeBytes -ne 4 -or
        $entry.MD5 -cne '51037A4A37730F52C8732586D3AAA316' -or $entry.Deleted) { throw 'Drive metadata contract failed.' }
    $raw.Hashes['SHA256'] = 'truncated'
    if (ConvertTo-DedupDriveEntry -Item $raw -FullPath 'example:file') { throw 'Accepted a malformed SHA-256 digest.' }
    if ((ConvertTo-DedupDriveConnectionPath 'example:/file') -cne 'example,type=drive,use_trash=true:file') {
        throw 'Drive backend or trash policy changed.'
    }

    $id = [guid]::NewGuid().ToString()
    $intent = [pscustomobject]@{ OperationId = $id; Action = 'QuarantineLocal'; SourcePath = 'C:\fixture'; Phase = 'INTENT' }
    $outcome = $intent.PSObject.Copy()
    foreach ($phase in 'COMMITTED','FAILED','ABORTED') {
        $outcome.Phase = $phase
        $state = Get-DedupWalPhase -Records @($intent, $outcome)
        if ($state[$id] -cne $phase) { throw "Invalid WAL phase transition to $phase." }
    }
    $outcome.SourcePath = 'C:\other'
    $rejected = $false
    try { $null = Get-DedupWalPhase -Records @($intent, $outcome) }
    catch {
        if ($_.Exception.Message -notlike '*SAFETY_ABORT*') { throw }
        $rejected = $true
    }
    if (!$rejected) { throw 'Accepted a rewritten WAL source path.' }
}
"Contracts passed. $($surface.Count) exports, $($cli.ScriptBlock.Ast.ParamBlock.Parameters.Count) CLI parameters, $($shapes.Count) schemas, 5 Drive vectors, $taskCount tasks, $($files.Count) files scanned, $($pins.Count) tools and $($actions.Count) actions pinned."
