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

function Get-BuildSyntaxTree {
    param([string]$Source)
    $errorsFound = $null
    $tree = [Management.Automation.Language.Parser]::ParseInput($Source, [ref]$null, [ref]$errorsFound)
    if ($errorsFound.Count) { throw ($errorsFound.Message -join "`n") }
    return $tree
}

function Get-BuildCommand {
    param($Tree, [string]$Name)
    foreach ($statement in $Tree.EndBlock.Statements) {
        if ($statement -isnot [Management.Automation.Language.PipelineAst] -or $statement.PipelineElements.Count -ne 1) { continue }
        $command = $statement.PipelineElements[0]
        if ($command -is [Management.Automation.Language.CommandAst] -and $command.GetCommandName() -eq $Name) {
            $command.Extent
        }
    }
}

$wrapperTree = Get-BuildSyntaxTree -Source $wrapper
$imports = @(Get-BuildCommand -Tree $wrapperTree -Name 'Import-Module')
if ($imports.Count -ne 1 -or $imports[0].Text -cne 'Import-Module (Join-Path $PSScriptRoot ''DedupMasterPro.psd1'') -ErrorAction Stop') {
    throw 'Expected exactly one module import in the launcher.'
}
$ast = Get-BuildSyntaxTree -Source $module
$lists = @($ast.EndBlock.Statements | Where-Object {
    $_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$sourceFiles'
})
if ($lists.Count -ne 1) { throw 'Expected one sourceFiles assignment in the module.' }
$files = $lists[0].Right.Expression.SafeGetValue()
if ($files -isnot [array] -or !$files.Count) { throw 'Expected a nonempty sourceFiles array.' }
$modulePrefix = $module.Substring(0, $lists[0].Extent.StartOffset)
$exports = @(Get-BuildCommand -Tree $ast -Name 'Export-ModuleMember')
if ($exports.Count -ne 1 -or $exports[0].StartOffset -le $lists[0].Extent.EndOffset) {
    throw 'Expected one module export after the source list.'
}
$moduleSuffix = $module.Substring($exports[0].StartOffset)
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
$bundle = $wrapper.Substring(0, $imports[0].StartOffset) + $loader + $wrapper.Substring($imports[0].EndOffset)
$bundle = $bundle.Replace("`r`n", "`n").TrimEnd() + "`n"
$null = Get-BuildSyntaxTree -Source $bundle
$output = [IO.Path]::GetFullPath($OutputPath, $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.Path)
if ($PSCmdlet.ShouldProcess($output, 'Write deterministic portable launcher')) {
    $directory = [IO.Path]::GetDirectoryName($output)
    $null = [IO.Directory]::CreateDirectory($directory)
    # Publish only a complete file. Replacing the directory entry also preserves
    # the contents of any other hardlinks to an earlier build.
    $temporary = [IO.Path]::Combine($directory, [IO.Path]::GetRandomFileName())
    $stream = [IO.FileStream]::new($temporary, 'CreateNew', 'Write', 'None')
    try {
        try {
            $stream.Write($utf8.GetBytes($bundle))
            $stream.Flush($true)
        } finally { $stream.Dispose() }
        [IO.File]::Move($temporary, $output, $true)
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
    Get-Item -LiteralPath $output
}
