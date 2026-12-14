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
$import = 'Import-Module (Join-Path $PSScriptRoot ''DedupMasterPro.psd1'') -ErrorAction Stop'
if ([regex]::Matches($wrapper, [regex]::Escape($import)).Count -ne 1) {
    throw 'Expected exactly one module import in the launcher.'
}
$errorsFound = $null
$ast = [Management.Automation.Language.Parser]::ParseInput($module, [ref]$null, [ref]$errorsFound)
if ($errorsFound.Count) { throw ($errorsFound.Message -join "`n") }
$lists = @($ast.EndBlock.Statements | Where-Object {
    $_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$sourceFiles'
})
if ($lists.Count -ne 1) { throw 'Expected one sourceFiles assignment in the module.' }
$files = $lists[0].Right.Expression.SafeGetValue()
if ($files -isnot [array] -or !$files.Count) { throw 'Expected a nonempty sourceFiles array.' }
$modulePrefix = $module.Substring(0, $lists[0].Extent.StartOffset)
$moduleSuffix = $module.Substring($module.IndexOf('Export-ModuleMember', [StringComparison]::Ordinal))
$nativeStart = $modulePrefix.IndexOf('    $nativeSources =', [StringComparison]::Ordinal)
$nativeEnd = $modulePrefix.IndexOf('    Add-Type -Path $nativeSources', [StringComparison]::Ordinal)
if ($nativeStart -lt 0 -or $nativeEnd -le $nativeStart) { throw 'Native module loader did not match the bundler.' }
$nativeEnd += '    Add-Type -Path $nativeSources'.Length
$modulePrefix = $modulePrefix.Substring(0, $nativeStart) +
    "    Add-Type -TypeDefinition @'`n$native`n$recycle`n'@" + $modulePrefix.Substring($nativeEnd)
$sections = foreach ($file in $files) {
    if ($file -isnot [string] -or $file -notmatch '\A(?:[\w-]+/)*[\w.-]+\.ps1\z') {
        throw "Invalid module source path: $file"
    }
    "# $file"
    [IO.File]::ReadAllText((Join-Path $repository "src/$file"), $utf8)
}
$moduleBody = @($modulePrefix, ($sections -join "`n"), $moduleSuffix) -join "`n"
$moduleBody = $moduleBody -replace '\A#Requires[^\r\n]+[\r\n]+', ''
$loader = "`$dedupModule = New-Module -Name DedupMasterPro -ScriptBlock {`n$moduleBody`n}`nImport-Module -ModuleInfo `$dedupModule"
$bundle = $wrapper.Replace($import, $loader)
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
