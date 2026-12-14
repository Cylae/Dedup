#Requires -Version 7.4
Describe 'Published walkthrough' {
    It 'produces the documented plan from both launchers in fresh processes' {
        $root = Join-Path $PSScriptRoot '..'
        $example = Join-Path $root 'examples/Preview-Duplicates.ps1'
        $null = New-Item -ItemType Directory -Path "$TestDrive/examples"
        Copy-Item -LiteralPath $example -Destination "$TestDrive/examples"
        $null = & "$root/scripts/Build-SingleFile.ps1" -OutputPath "$TestDrive/dist/DedupMasterPro.ps1"
        foreach ($portable in $false, $true) {
            $file = if ($portable) { "$TestDrive/examples/Preview-Duplicates.ps1" } else { $example }
            $output = & "$PSHOME/pwsh.exe" -NoProfile -NonInteractive -Command {
                param($Example, $UseBundle)
                & $Example -Portable:$UseBundle | ConvertTo-Json -Compress
            } -Args $file,$portable
            $LASTEXITCODE | Should -Be 0
            $row = $output | ConvertFrom-Json
            $row.DryRun | Should -BeTrue
            $row.Action | Should -BeExactly 'QuarantineLocal'
            $row.Target | Should -BeExactly 'copy.txt'
            $row.Survivor | Should -BeExactly 'original.txt'
            $row.Bytes | Should -Be 16
        }
    }

    It 'resolves repository links and section anchors in the user guides' {
        $root = Join-Path $PSScriptRoot '..'
        $pages = Get-ChildItem -Path "$root/README.md","$root/docs/*.md" -File
        $broken = foreach ($page in $pages) {
            $content = [IO.File]::ReadAllText($page.FullName)
            foreach ($link in [regex]::Matches($content, '\]\((?!https?://)([^)\s]+)\)')) {
                $parts = $link.Groups[1].Value.Split('#', 2)
                $path = if ($parts[0]) { Join-Path $page.DirectoryName $parts[0] } else { $page.FullName }
                if (![IO.File]::Exists($path)) { "$($page.Name) $link"; continue }
                if ($parts.Count -eq 2) {
                    $headings = foreach ($line in [IO.File]::ReadAllLines($path)) {
                        if ($line -match '^#+ (.+)$') { ($Matches[1].ToLowerInvariant() -replace '[^\w -]', '').Replace(' ', '-') }
                    }
                    if ($parts[1] -cnotin $headings) { "$($page.Name) $link" }
                }
            }
        }
        $broken | Should -BeNullOrEmpty
    }
}
