#Requires -Version 7.4
[CmdletBinding()]
param([Parameter(Mandatory)][ValidateSet('build','static','contracts','lab','pester')][string]$Stage)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandArgumentPassing = 'Standard'
if (!$env:DEDUP_LAB_MODULES) { throw 'Run this stage through the gatekeeper.' }
# pwsh can prepend the user module directory on startup. Only allow the lab
# copies and the Windows/PowerShell system modules for all gate steps.
$env:PSModulePath = $env:DEDUP_LAB_MODULES
$root = [IO.Path]::GetDirectoryName($PSScriptRoot)
Set-Location -LiteralPath $root
switch ($Stage) {
    'build' {
        $bundle = & ./scripts/Build-SingleFile.ps1
        $digest = (Get-FileHash -LiteralPath $bundle.FullName -Algorithm SHA256).Hash
        $repeat = & ./scripts/Build-SingleFile.ps1
        if ($digest -cne (Get-FileHash -LiteralPath $repeat.FullName -Algorithm SHA256).Hash) {
            throw 'The second standalone build differs from the first.'
        }
        "Repeated build SHA-256: $digest"
    }
    'static' { & ./scripts/Test-Repository.ps1 -StaticOnly }
    'contracts' { & ./.autonomy/Test-Contracts.ps1 }
    'lab' { & ./.autonomy/Test-Lab.ps1 }
    'pester' { & ./scripts/Test-Repository.ps1 -PesterOnly }
}
