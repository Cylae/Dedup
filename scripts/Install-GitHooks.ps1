#Requires -Version 7.4
<#
.SYNOPSIS
Enable the repository's verification hooks in local Git configuration.
.DESCRIPTION
Run from a trusted checkout. Existing hook files and custom hooksPath settings
are preserved. Use -WhatIf to inspect the proposed local change.
#>
[CmdletBinding(SupportsShouldProcess)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandArgumentPassing = 'Standard'
$PSNativeCommandUseErrorActionPreference = $false

if ($env:GIT_DIR -or $env:GIT_WORK_TREE -or $env:GIT_COMMON_DIR) {
    throw 'Run this installer outside a Git operation with directory overrides cleared.'
}
$git = (Get-Command -Name git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$top = & $git -C $root rev-parse --show-toplevel
if ($LASTEXITCODE -ne 0 -or [IO.Path]::GetFullPath($top) -ne $root) {
    throw 'The directory containing scripts must be the root of a Git checkout.'
}

$hooks = Join-Path $root '.githooks'
$names = 'pre-commit', 'pre-push'
foreach ($relative in '.githooks/pre-commit', '.githooks/pre-push', '.autonomy/gatekeeper') {
    $item = Get-Item -LiteralPath (Join-Path $root $relative) -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        ($item.Directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Expected a regular checkout file at $relative."
    }
}
$unexpected = @(Get-ChildItem -LiteralPath $hooks -Force | Where-Object Name -NotIn $names)
if ($unexpected.Count) { throw 'Review unexpected entries in .githooks before enabling it.' }

$current = @(& $git -C $root config --get-all core.hooksPath)
if ($LASTEXITCODE -notin 0, 1) { throw 'Could not inspect Git hooksPath configuration.' }
if ($current.Count) {
    if ($current.Count -eq 1 -and $current[0] -ceq '.githooks') {
        Write-Output 'Repository hooks are already enabled.'
        return
    }
    throw 'An existing core.hooksPath is configured. Integrate the verification commands into those hooks manually.'
}
$defaultHooks = & $git -C $root rev-parse --path-format=absolute --git-path hooks
if ($LASTEXITCODE -ne 0 -or !$defaultHooks) { throw 'Could not locate the Git hooks directory.' }
if (Test-Path -LiteralPath $defaultHooks) {
    $existing = @(Get-ChildItem -LiteralPath $defaultHooks -Force | Where-Object Name -NotLike '*.sample')
    if ($existing.Count) { throw 'Existing Git hooks found. Integrate the verification commands into those hooks manually.' }
}

if ($PSCmdlet.ShouldProcess($root, 'Set repository-local core.hooksPath to .githooks')) {
    & $git -C $root config --local core.hooksPath .githooks
    if ($LASTEXITCODE -ne 0) { throw 'Could not enable repository hooks.' }
    Write-Output 'Enabled pre-commit and pre-push verification in local Git configuration.'
}
