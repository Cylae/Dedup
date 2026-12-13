#Requires -Version 7.4
[CmdletBinding(DefaultParameterSetName='Progress')]
param(
    [Parameter(Mandatory, ParameterSetName='Failure')][ValidatePattern('\A[a-z0-9-]+\z')][string]$Failure,
    [Parameter(Mandatory, ParameterSetName='Failure')][ValidatePattern('\S')][string]$Acceptance,
    [Parameter(Mandatory, ParameterSetName='Review')][string[]]$Verified,
    [Parameter(Mandatory, ParameterSetName='Review')][ValidatePattern('\A[a-z0-9][a-z0-9_-]*\z')][string]$Reviewer,
    [Parameter(Mandatory, ParameterSetName='Review')][ValidatePattern('\S')][string]$Evidence,
    [string]$Phase
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandArgumentPassing = 'Standard'

function Write-CheckpointFile {
    param([string]$Path, $Document)
    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $json = ConvertTo-Json -InputObject $Document -Depth 20 -WarningAction Stop
        [IO.File]::WriteAllText($temporary, $json + [char]10, [Text.UTF8Encoding]::new($false,$true))
        [IO.File]::Move($temporary, $Path, $true)
    } finally { [IO.File]::Delete($temporary) }
}

$taskPath = Join-Path $PSScriptRoot 'backlog.json'
$statePath = Join-Path $PSScriptRoot 'state.json'
$key = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($taskPath)))
$mutex = [Threading.Mutex]::new($false, "Local\DedupCheckpoint-$key")
$held = $false
try {
    try { $held = $mutex.WaitOne([TimeSpan]::FromSeconds(10)) }
    catch [Threading.AbandonedMutexException] { $held = $true }
    if (!$held) { throw 'Another checkpoint is still pending.' }
    $backlog = Get-Content -LiteralPath $taskPath -Raw | ConvertFrom-Json -AsHashtable
    $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json -AsHashtable
    $index = @{}
    foreach ($task in $backlog.tasks) { $index.Add($task.id, $task) }
    $sha = git -C $PSScriptRoot rev-parse --verify HEAD
    if ($LASTEXITCODE) { throw 'Could not identify the checkpoint commit.' }
    if ($Failure) {
        $id = "fix-$Failure"
        $existing = $index[$id]
        if (!$existing) {
            $existing = [ordered]@{
                id = $id; title = "Investigate and correct $Failure gate failure"; depends_on = @()
                owner_agent = 'remediation'; acceptance_cmd = $Acceptance; retries = 0; status = 'FAILED'
            }
            $backlog.tasks += $existing
        }
        $existing.retries++
        $existing.status = 'FAILED'
        $existing.last_failure_commit = $sha
        $existing.acceptance_cmd = $Acceptance
        $existing.Remove('reviewer')
        $existing.Remove('evidence')
        $Phase = 'remediation'
    }
    $reviewed = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $Verified) {
        if (!$reviewed.Add($id)) { throw "Duplicate review request for $id." }
        if (!$index.ContainsKey($id)) { throw "Unknown task $id." }
        $task = $index[$id]
        if ($task.owner_agent -eq $Reviewer) { throw "Independent review required for $id." }
        foreach ($dep in $task.depends_on) {
            if ($index[$dep].status -ne 'VERIFIED') { throw "Unverified dependency $dep for $id." }
        }
        $task.status = 'VERIFIED'
        $task.reviewer = $Reviewer
        $task.evidence = $Evidence
    }
    if ($Phase) { $state.phase = $Phase }
    $state.branch = git -C $PSScriptRoot branch --show-current
    $state.checkpoint_commit = $sha
    $state.checkpoint_utc = [DateTime]::UtcNow.ToString('o')
    if ($Failure -or $Verified) { Write-CheckpointFile $taskPath $backlog }
    Write-CheckpointFile $statePath $state
} finally {
    if ($held) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
