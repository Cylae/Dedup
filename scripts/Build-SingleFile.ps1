#Requires -Version 7.4
[CmdletBinding(SupportsShouldProcess)]
param([string]$OutputPath = (Join-Path $PSScriptRoot '../dist/DedupMasterPro.ps1'))

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repository = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$wrapper = [IO.File]::ReadAllText((Join-Path $repository 'DedupMaster.ps1'), $utf8)
$module = [IO.File]::ReadAllText((Join-Path $repository 'DedupMasterPro.psm1'), $utf8)
$native = [IO.File]::ReadAllText((Join-Path $repository 'src/Native/DedupNativeV3.cs'), $utf8)
$recycle = [IO.File]::ReadAllText((Join-Path $repository 'src/Native/DedupRecycleBin.cs'), $utf8)
$modulePrefix = $module.Substring(0, $module.IndexOf('$sourceFiles = @(', [StringComparison]::Ordinal))
$moduleSuffix = $module.Substring($module.IndexOf('Export-ModuleMember', [StringComparison]::Ordinal))
$nativeStart = $modulePrefix.IndexOf('    $nativeSources =', [StringComparison]::Ordinal)
$nativeEnd = $modulePrefix.IndexOf('    Add-Type -Path $nativeSources', [StringComparison]::Ordinal) +
    '    Add-Type -Path $nativeSources'.Length
if ($nativeStart -lt 0 -or $nativeEnd -le $nativeStart) { throw 'Native module loader did not match the bundler.' }
$modulePrefix = $modulePrefix.Substring(0, $nativeStart) +
    "    Add-Type -TypeDefinition @'`n$native`n$recycle`n'@" + $modulePrefix.Substring($nativeEnd)
$files = [regex]::Matches($module, "'((?:Core|Native|Cloud|Dedup|Actions|Audit|UI)/[^']+\.ps1)'")
$sections = foreach ($file in $files) {
    "# $($file.Groups[1].Value)"
    [IO.File]::ReadAllText((Join-Path $repository "src/$($file.Groups[1].Value)"), $utf8)
}
$moduleBody = @($modulePrefix, ($sections -join "`n"), $moduleSuffix) -join "`n"
$moduleBody = $moduleBody -replace '\A#Requires[^\r\n]+[\r\n]+', ''
$loader = "`$dedupModule = New-Module -Name DedupMasterPro -ScriptBlock {`n$moduleBody`n}`nImport-Module -ModuleInfo `$dedupModule"
$bundle = $wrapper.Replace('Import-Module (Join-Path $PSScriptRoot ''DedupMasterPro.psd1'') -ErrorAction Stop', $loader)
$bundle = $bundle.Replace("`r`n", "`n").TrimEnd() + "`n"
$parseErrors = $null
$null = [Management.Automation.Language.Parser]::ParseInput($bundle, [ref]$null, [ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors.Message -join "`n") }
$output = [IO.Path]::GetFullPath($OutputPath)
if ($PSCmdlet.ShouldProcess($output, 'Write deterministic portable launcher')) {
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($output))
    [IO.File]::WriteAllText($output, $bundle, $utf8)
    Get-Item -LiteralPath $output
}
