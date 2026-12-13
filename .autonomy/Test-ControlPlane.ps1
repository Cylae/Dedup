#Requires -Version 7.4
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandArgumentPassing = 'Standard'
$PSNativeCommandUseErrorActionPreference = $true
$script:checks = 0

function Assert-ControlCondition {
    param([bool]$Condition, [string]$Name)
    if (!$Condition) { throw "Control-plane check failed. $Name" }
    $script:checks++
}

function Assert-ControlRejection {
    param([scriptblock]$Operation, [string]$Pattern, [switch]$Validation)
    $caught = $null
    try { & $Operation } catch { $caught = $_ }
    if (!$caught) { throw "Expected rejection of $Operation" }
    if ($Validation) {
        Assert-ControlCondition ($caught.Exception -is [Management.Automation.ParameterBindingException]) 'Expected parameter validation'
    } else {
        Assert-ControlCondition ($caught.Exception.Message -like $Pattern) "Unexpected error. $($caught.Exception.Message)"
    }
}

$clock = [Diagnostics.Stopwatch]::StartNew()
$parent = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
$prefix = "DedupControl-$([guid]::NewGuid().ToString('N'))-"
$sandbox = [IO.Directory]::CreateTempSubdirectory($prefix)
$savedGit = @(Get-ChildItem Env:GIT_*)
try {
    # A hook may be running with a temporary index. Never inherit its Git
    # directories, configuration, tracing, identity or object store.
    foreach ($item in $savedGit) { [Environment]::SetEnvironmentVariable($item.Name, $null) }
    $env:GIT_CONFIG_GLOBAL = Join-Path $sandbox.FullName 'global.gitconfig'
    $env:GIT_CONFIG_NOSYSTEM = '1'
    $repo = Join-Path $sandbox.FullName 'trial checkout'
    $empty = [IO.Directory]::CreateDirectory((Join-Path $sandbox.FullName 'template'))
    git init --quiet --initial-branch=controls --template=$($empty.FullName) -- $repo
    $gitRoot = [IO.Path]::GetFullPath((git -C $repo rev-parse --show-toplevel))
    Assert-ControlCondition ($gitRoot -eq $repo -and [IO.Directory]::Exists((Join-Path $repo '.git'))) 'Temporary repository identity'
    git -C $repo -c user.name=ControlTest -c user.email=fixture@example.invalid commit --quiet --allow-empty -m 'Disposable verification fixture'
    $head = git -C $repo rev-parse --verify HEAD

    $source = [IO.Path]::GetDirectoryName($PSScriptRoot)
    $control = [IO.Directory]::CreateDirectory((Join-Path $repo '.autonomy')).FullName
    $scripts = [IO.Directory]::CreateDirectory((Join-Path $repo 'scripts')).FullName
    foreach ($name in 'Checkpoint.ps1','backlog.json','state.json','gatekeeper') {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $control
    }
    Copy-Item -LiteralPath (Join-Path $source 'scripts/Install-GitHooks.ps1') -Destination $scripts
    Copy-Item -LiteralPath (Join-Path $source '.githooks') -Destination $repo -Recurse
    $checkpoint = Join-Path $control 'Checkpoint.ps1'
    $backlog = Join-Path $control 'backlog.json'
    $state = Join-Path $control 'state.json'
    $install = Join-Path $scripts 'Install-GitHooks.ps1'

    # Exercise the actual transition logic on a controlled two-node dependency.
    $graph = Get-Content -LiteralPath $backlog -Raw | ConvertFrom-Json -AsHashtable
    $graph.tasks = @(
        @{ id = 'a'; owner_agent = 'builder'; status = 'IN_PROGRESS'; depends_on = @() }
        @{ id = 'b'; owner_agent = 'builder'; status = 'PENDING'; depends_on = @('a') }
    )
    $graph | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $backlog -Encoding utf8NoBOM
    $before = (Get-FileHash -LiteralPath $backlog).Hash
    Assert-ControlRejection { & $checkpoint -Verified a -Reviewer BUILDER -Evidence test } '*Independent review required*'
    Assert-ControlRejection { & $checkpoint -Verified a -Reviewer 'builder ' -Evidence test } -Validation
    Assert-ControlRejection { & $checkpoint -Verified a -Reviewer qa -Evidence ' ' } -Validation
    Assert-ControlRejection { & $checkpoint -Failure lab -Acceptance ' ' } -Validation
    Assert-ControlRejection { & $checkpoint -Verified b -Reviewer qa -Evidence test } '*Unverified dependency*'
    Assert-ControlRejection { & $checkpoint -Verified a,A -Reviewer qa -Evidence test } '*Duplicate review*'
    Assert-ControlRejection { & $checkpoint -Verified a,missing -Reviewer qa -Evidence test } '*Unknown task*'
    Assert-ControlCondition ((Get-FileHash -LiteralPath $backlog).Hash -eq $before) 'Failed batch changed the graph'

    & $checkpoint -Failure lab -Acceptance 'initial check'
    & $checkpoint -Failure lab -Acceptance 'second check'
    $graph = Get-Content -LiteralPath $backlog -Raw | ConvertFrom-Json -AsHashtable
    $ticket = $graph.tasks[2]
    Assert-ControlCondition ($graph.tasks.Count -eq 3 -and $ticket.id -eq 'fix-lab' -and $ticket.retries -eq 2 -and
        $ticket.status -eq 'FAILED' -and $ticket.last_failure_commit -eq $head -and $ticket.acceptance_cmd -eq 'second check') 'Failure creation and retry'
    Assert-ControlRejection { & $checkpoint -Verified fix-lab -Reviewer remediation -Evidence test } '*Independent review required*'
    & $checkpoint -Verified a,b,fix-lab -Reviewer qa -Evidence 'fixture passed' -Phase 'testing'
    $graph = Get-Content -LiteralPath $backlog -Raw | ConvertFrom-Json -AsHashtable
    foreach ($task in $graph.tasks) {
        Assert-ControlCondition ($task.status -eq 'VERIFIED' -and $task.reviewer -eq 'qa' -and $task.evidence -eq 'fixture passed') 'Independent approval'
    }
    $snapshot = Get-Content -LiteralPath $state -Raw | ConvertFrom-Json -AsHashtable
    Assert-ControlCondition ($snapshot.phase -eq 'testing' -and $snapshot.branch -eq 'controls' -and $snapshot.checkpoint_commit -eq $head) 'Checkout checkpoint'
    & $checkpoint -Failure lab -Acceptance 'third check'
    $ticket = (Get-Content -LiteralPath $backlog -Raw | ConvertFrom-Json -AsHashtable).tasks[2]
    Assert-ControlCondition ($ticket.status -eq 'FAILED' -and $ticket.retries -eq 3 -and !$ticket.Contains('reviewer') -and !$ticket.Contains('evidence')) 'Reopening clears old approval'

    $config = Join-Path $repo '.git/config'
    $before = (Get-FileHash -LiteralPath $config).Hash
    & $install -WhatIf
    [IO.File]::WriteAllLines($env:GIT_CONFIG_GLOBAL, [string[]]@('[core]', 'hooksPath = other'))
    Assert-ControlRejection { & $install } '*existing core.hooksPath*'
    [IO.File]::WriteAllText($env:GIT_CONFIG_GLOBAL, '')
    $defaults = [IO.Directory]::CreateDirectory((Join-Path $repo '.git/hooks'))
    $custom = Join-Path $defaults.FullName 'pre-rebase'
    [IO.File]::WriteAllText($custom, '# local hook')
    Assert-ControlRejection { & $install } '*Existing Git hooks found*'
    Assert-ControlCondition ((Get-FileHash -LiteralPath $config).Hash -eq $before -and [IO.File]::ReadAllText($custom) -ceq '# local hook') 'Installer overrode existing settings'
    Rename-Item -LiteralPath $custom -NewName 'pre-rebase.sample'
    $null = & $install
    $null = & $install
    $paths = @(git -C $repo config --local --get-all core.hooksPath)
    Assert-ControlCondition ($paths.Count -eq 1 -and $paths[0] -ceq '.githooks') 'Repeatable local hook installation'
    Assert-ControlCondition ([IO.File]::ReadAllText($env:GIT_CONFIG_GLOBAL) -ceq '') 'Installer touched global configuration'

    "Control-plane checks passed. $script:checks assertions in $($clock.ElapsedMilliseconds) ms."
} finally {
    foreach ($key in 'GIT_CONFIG_GLOBAL','GIT_CONFIG_NOSYSTEM') { [Environment]::SetEnvironmentVariable($key, $null) }
    foreach ($item in $savedGit) { [Environment]::SetEnvironmentVariable($item.Name, $item.Value) }
    $path = [IO.Path]::GetFullPath($sandbox.FullName)
    if ([IO.Path]::GetDirectoryName($path) -ne $parent -or !$sandbox.Name.StartsWith($prefix, [StringComparison]::Ordinal) -or
        ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Unexpected control-plane sandbox location.'
    }
    Remove-Item -LiteralPath $path -Recurse -Force
}
