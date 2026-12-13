#Requires -Version 7.4
[CmdletBinding(DefaultParameterSetName = 'All')]
param(
    [Parameter(ParameterSetName = 'Static')][switch]$StaticOnly,
    [Parameter(ParameterSetName = 'Functional')][switch]$PesterOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repository = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
if ($PesterOnly) {
    $pester = Get-Module -ListAvailable -Name Pester |
        Where-Object { $_.Version.Major -eq 5 } | Sort-Object Version -Descending | Select-Object -First 1
    if (!$pester) { throw 'Pester 5 is required. Install with Install-PSResource Pester -Version "[5.0.0,6.0.0)".' }
    Import-Module $pester.Path -Force -ErrorAction Stop
    $configuration = New-PesterConfiguration
    $configuration.Run.Path = Join-Path $repository 'tests'
    $configuration.Run.PassThru = $true
    $configuration.Output.Verbosity = 'Detailed'
    $result = Invoke-Pester -Configuration $configuration
    Write-Output "Pester $($pester.Version): $($result.PassedCount) passed, $($result.FailedCount) failed, $($result.SkippedCount) skipped."
    if ($result.Result -ne 'Passed' -or $result.TotalCount -eq 0 -or $result.SkippedCount -gt 0) {
        throw "Pester verification incomplete or failed: $($result.Result)."
    }
    return
}

$sources = @(Get-ChildItem -LiteralPath $repository -File -Recurse -Force |
    Where-Object { $_.Extension -in '.ps1','.psm1','.psd1','.cs','.json','.jsonl','.csv' -and
        !$_.FullName.StartsWith((Join-Path $repository '.git\'), [StringComparison]::OrdinalIgnoreCase) } |
    Sort-Object FullName)
$powershell = @($sources | Where-Object Extension -In '.ps1','.psm1','.psd1')
$issues = [Collections.Generic.List[string]]::new()
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$encodingIssueCount = 0
foreach ($file in $sources) {
    try {
        $bytes = [IO.File]::ReadAllBytes($file.FullName)
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) {
            throw 'UTF-8 BOM found.'
        }
        $decoded = $utf8.GetString($bytes)
        if ($file.Extension -in '.ps1','.psm1','.psd1','.cs' -and $decoded -match '[^\x09\x0A\x0D\x20-\x7E]') {
            throw 'Unexpected non-ASCII source character.'
        }
    } catch {
        $encodingIssueCount++
        $issues.Add("$($file.FullName): $_")
    }
}
$syntaxIssueCount = 0
foreach ($file in $powershell) {
    $syntaxErrors = $null
    $null = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$syntaxErrors)
    foreach ($syntaxError in $syntaxErrors) {
        $syntaxIssueCount++
        $issues.Add("$($file.FullName):$($syntaxError.Extent.StartLineNumber): $($syntaxError.Message)")
    }
}
Write-Output "AST: $($powershell.Count) files, $syntaxIssueCount errors."
Write-Output "Encoding: $($sources.Count) files, $encodingIssueCount violations."

Import-Module PSScriptAnalyzer -MinimumVersion 1.24 -ErrorAction Stop
# Use the exact AST inventory (including the portable build), and identify
# any analyzer engine failure by filename. Do not silently drop a file.
$analysis = @(foreach ($file in $powershell) {
    try { Invoke-ScriptAnalyzer -Path $file.FullName -ErrorAction Stop }
    catch { throw "PSScriptAnalyzer failed on $($file.FullName): $($_.Exception.Message)" }
})
foreach ($diagnostic in $analysis) {
    $issues.Add("$($diagnostic.ScriptName):$($diagnostic.Line): $($diagnostic.Severity) $($diagnostic.RuleName) $($diagnostic.Message)")
}
$errorCount = @($analysis | Where-Object Severity -EQ Error).Count
$warningCount = @($analysis | Where-Object Severity -EQ Warning).Count
$informationCount = @($analysis | Where-Object Severity -EQ Information).Count
Write-Output "PSScriptAnalyzer: $errorCount errors, $warningCount warnings, $informationCount information findings."
if ($issues.Count) { throw ($issues -join "`n") }

if (!$StaticOnly) {
    # Analyzer command resolution can load assemblies from a different installed Pester major version.
    $PSNativeCommandArgumentPassing = 'Standard'
    $PSNativeCommandUseErrorActionPreference = $false
    & (Join-Path $PSHOME 'pwsh.exe') -NoLogo -NoProfile -File $PSCommandPath -PesterOnly
    if ($LASTEXITCODE -ne 0) { throw "Pester verification exited with code $LASTEXITCODE." }
}
