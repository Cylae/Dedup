#Requires -Version 7.4
Describe 'Portable launcher build' {
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path "$root/scripts","$root/src/Extensions"
        Copy-Item "$PSScriptRoot/../scripts/Build-SingleFile.ps1" "$root/scripts"
        Copy-Item "$PSScriptRoot/../DedupMaster.ps1","$PSScriptRoot/../DedupMasterPro.psm1" $root
        Copy-Item "$PSScriptRoot/../src/*" "$root/src" -Recurse -Force
        $script:builder = "$root/scripts/Build-SingleFile.ps1"
    }

    It 'includes new folders in module order and ignores paths in comments' {
        $modulePath = "$root/DedupMasterPro.psm1"
        $module = [IO.File]::ReadAllText($modulePath)
        $module = $module.Replace("'Core/Logging.ps1'", "'Extensions/First.ps1', 'Core/Logging.ps1'")
        [IO.File]::WriteAllText($modulePath, $module + "`n# 'Core/Missing.ps1'")
        [IO.File]::WriteAllText("$root/src/Extensions/First.ps1", '# Extension fixture')
        $bundle = & $builder
        $content = [IO.File]::ReadAllText($bundle.FullName)
        $content | Should -Match '(?s)# Extension fixture.*# Core/Logging\.ps1'
    }

    It 'preserves an existing bundle when the launcher import changes' {
        $output = "$root/previous.ps1"
        [IO.File]::WriteAllText($output, '# Previous build')
        [IO.File]::WriteAllText("$root/DedupMaster.ps1", 'Import-Module DedupMasterPro')
        { & $builder -OutputPath $output } | Should -Throw '*exactly one module import*'
        [IO.File]::ReadAllText($output) | Should -BeExactly '# Previous build'
    }
}
