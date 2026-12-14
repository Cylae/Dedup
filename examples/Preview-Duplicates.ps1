#Requires -Version 7.4
<#
.SYNOPSIS
Preview one duplicate pair and a same-size edit using disposable local files.
.DESCRIPTION
Run from the checkout. Use -Portable after building dist/DedupMasterPro.ps1.
The example always invokes AutoPilot with WhatIf and never accepts user data paths.
#>
[CmdletBinding()]
param([switch]$Portable)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$launcher = if ($Portable) { '../dist/DedupMasterPro.ps1' } else { '../DedupMaster.ps1' }
$launcher = Join-Path $PSScriptRoot $launcher
if (![IO.File]::Exists($launcher)) { throw 'Build the portable script with scripts/Build-SingleFile.ps1 first.' }

$folder = [IO.Directory]::CreateTempSubdirectory('DedupPreview-')
$files = [ordered]@{
    'original.txt' = 'invoice: paid 01'
    'copy.txt'     = 'invoice: paid 01'
    'edited.txt'   = 'invoice: paid 02'
}
try {
    foreach ($name in $files.Keys) {
        [IO.File]::WriteAllText((Join-Path $folder.FullName $name), $files[$name])
    }
    $options = @{
        AutoMode = $true
        AutoStrategy = 'QuarantineOnly'
        LocalPaths = $folder.FullName
        StateDirectory = Join-Path $folder.FullName 'state'
        ProtectedPaths = Join-Path $folder.FullName 'original.txt'
        MinSizeMB = 0
        WhatIf = $true
    }
    $preview = & $launcher @options
    if (!$preview.DryRun -or $preview.Plan.Count -ne 1 -or $preview.Results.Count -or
        $preview.PlanPath -or $preview.WalPath -or [IO.Directory]::Exists($options.StateDirectory)) {
        throw 'Expected a single in-memory action and no saved state. Check that the temporary folder is on eligible local storage.'
    }
    $row = $preview.Plan[0]
    [pscustomobject]@{
        DryRun = $preview.DryRun
        Action = $row.Action
        Target = [IO.Path]::GetFileName($row.TargetPath)
        Survivor = [IO.Path]::GetFileName($row.SurvivorPath)
        Bytes = $row.SizeBytes
    }
} finally {
    # Delete only the three known fixtures. Leave any unexpected contents intact.
    $folder.Refresh()
    if ($folder.Exists -and !($folder.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        foreach ($name in $files.Keys) { [IO.File]::Delete((Join-Path $folder.FullName $name)) }
        $folder.Delete($false)
    }
}
