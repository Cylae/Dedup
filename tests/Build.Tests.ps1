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

    It 'requires executable loader commands even when the expected text survives in comments' {
        $launcher = "$root/DedupMaster.ps1"
        $original = [IO.File]::ReadAllText($launcher)
        [IO.File]::WriteAllText($launcher, $original.Replace('Import-Module ', '# Import-Module '))
        { & $builder } | Should -Throw '*exactly one module import*'
        [IO.File]::WriteAllText($launcher, $original)
        $module = "$root/DedupMasterPro.psm1"
        [IO.File]::WriteAllText($module, [IO.File]::ReadAllText($module).Replace('Export-ModuleMember', 'Write-Output'))
        { & $builder } | Should -Throw '*one module export*'
        "$root/dist" | Should -Not -Exist
    }

    It 'replaces a prior output without writing through its hardlinks' {
        $output = "$root/portable.ps1"
        $archive = "$root/preserved.ps1"
        [IO.File]::WriteAllText($archive, '# Old version')
        $null = New-Item -ItemType HardLink -Path $output -Target $archive
        $bundle = & $builder -OutputPath $output
        $bundle.Length | Should -BeGreaterThan 1000
        [IO.File]::ReadAllText($archive) | Should -BeExactly '# Old version'
        $first = (Get-FileHash -LiteralPath $output).Hash
        $null = & $builder -OutputPath $output
        (Get-FileHash -LiteralPath $output).Hash | Should -BeExactly $first
    }

    It 'keeps a locked output intact and removes temporary build files after a failed publish' {
        $directory = [IO.Directory]::CreateDirectory("$root/dist").FullName
        $output = Join-Path $directory 'portable.ps1'
        [IO.File]::WriteAllText($output, '# Locked version')
        $lock = [IO.File]::Open($output, 'Open', 'Read', 'Read')
        try { { & $builder -OutputPath $output } | Should -Throw }
        finally { $lock.Dispose() }
        [IO.File]::ReadAllText($output) | Should -BeExactly '# Locked version'
        @(Get-ChildItem -LiteralPath $directory -Force).Count | Should -Be 1
    }
}
