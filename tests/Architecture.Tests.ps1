#Requires -Version 7.4
using namespace System.Management.Automation.Language

Describe 'Module composition' {
    BeforeAll {
        $module = Import-Module "$PSScriptRoot/../DedupMasterPro.psd1" -Force -PassThru
        $root = Join-Path $module.ModuleBase 'src'
        $files = @(& $module { $script:sourceFiles })
        $owners = @{}
        $calls = @{}
        foreach ($file in $files) {
            $tree = [Parser]::ParseFile((Join-Path $root $file), [ref]$null, [ref]$null)
            foreach ($statement in $tree.EndBlock.Statements) {
                if ($statement -isnot [FunctionDefinitionAst]) { throw "Unexpected top-level code in $file" }
                if ($owners.ContainsKey($statement.Name)) { throw "Duplicate function $($statement.Name) in $file" }
                $owners.Add($statement.Name, $file)
            }
            $commands = $tree.FindAll({ param($node) $node -is [CommandAst] }, $true)
            $calls[$file] = @($commands | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | Sort-Object -Unique)
        }
    }

    It 'loads each PowerShell source once in both module and portable builds' {
        $sources = Get-ChildItem -LiteralPath $root -File -Recurse -Filter '*.ps1' |
            ForEach-Object { [IO.Path]::GetRelativePath($root, $_.FullName).Replace('\', '/') }
        Compare-Object $sources $files -CaseSensitive | Should -BeNullOrEmpty
    }

    It 'keeps direct calls between files acyclic and dependencies ahead of callers' {
        $loaded = @{}
        $violations = foreach ($file in $files) {
            $loaded[$file] = $true
            foreach ($name in $calls[$file]) {
                if ($owners.ContainsKey($name) -and !$loaded.ContainsKey($owners[$name])) {
                    "$file calls $name before $($owners[$name])"
                }
            }
        }
        $violations | Should -BeNullOrEmpty
    }
}
