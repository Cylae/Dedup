[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '',
    Justification = 'Pester exposes BeforeEach fixtures to subsequent It blocks.')]
param()

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../DedupMasterPro.psd1') -Force
    $script:Native = 'DedupMaster.Native.DedupNativeV3' -as [type]
}

Describe 'Native NTFS file operations' {
    BeforeEach {
        $caseRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = [IO.Directory]::CreateDirectory($caseRoot)
        $keeper = Join-Path $caseRoot 'keeper.bin'
        $target = Join-Path $caseRoot 'duplicate.bin'
        $backup = Join-Path $caseRoot 'duplicate.bin.dedup_bak_test'
        [IO.File]::WriteAllBytes($keeper, [byte[]](3,1,4,1,5,9))
        [IO.File]::Copy($keeper, $target)
        $digest = $script:Native::HashFile($keeper, $false).SHA256
    }

    It 'replaces a hidden read-only system duplicate and verifies both NTFS peers' {
        [IO.File]::SetAttributes($target, [IO.FileAttributes]'Hidden,ReadOnly,System')
        $prior = $script:Native::GetIdentity($target)
        $canonical = $script:Native::GetIdentity($keeper)
        $canonical.FileSystem | Should -BeExactly 'NTFS'
        $script:Native::ReplaceWithHardlinkAtomic($target, $keeper, $backup, $digest, $prior.InodeKey, $canonical.InodeKey)
        $replacement = $script:Native::GetIdentity($target)
        $replacement.InodeKey | Should -BeExactly $canonical.InodeKey
        $replacement.NumberOfLinks | Should -Be 2
        @($script:Native::GetHardlinkPaths($keeper)).Count | Should -Be 2
        [IO.File]::Exists($backup) | Should -BeFalse
    }

    It 'restores the original inode after a real Win32 link-creation failure' {
        $prior = $script:Native::GetIdentity($target)
        $flags = [Reflection.BindingFlags]'Static,NonPublic'
        $create = $script:Native.GetMethod('CreateHardLinkW', $flags)
        $injectFailure = {
            param($newPath, $existingPath)
            if ([IO.File]::Exists($newPath) -or ![IO.File]::Exists($backup)) {
                throw 'Expected the original path to be staged before link creation.'
            }
            # Windows must refuse creation because the proposed link name already exists.
            $existing = $existingPath.PSObject.BaseObject
            return $create.Invoke($null, @($existing, $existing, [IntPtr]::Zero))
        }.GetNewClosure()
        $callback = [Func[string,string,bool]]$injectFailure
        $start = $script:Native.GetMethod('ReplaceWithHardlinkCore', $flags)
        $arguments = @($target, $keeper, $backup, $digest, $prior.InodeKey) | ForEach-Object { $_.PSObject.BaseObject }
        { $start.Invoke($null, ($arguments + @($null, $null, $null, $null, $callback))) } |
            Should -Throw -ExpectedMessage '*CreateHardLink*'
        $script:Native::GetIdentity($target).InodeKey | Should -BeExactly $prior.InodeKey
        $script:Native::HashFile($target, $false).SHA256 | Should -BeExactly $digest
        [IO.File]::Exists($backup) | Should -BeFalse
    }

    It 'restores the original inode and late alternate stream after creating the new link' {
        $prior = $script:Native::GetIdentity($target)
        $flags = [Reflection.BindingFlags]'Static,NonPublic'
        $create = $script:Native.GetMethod('CreateHardLinkW', $flags)
        $injectStream = {
            param($newPath, $existingPath)
            if (!$create.Invoke($null, @($newPath.PSObject.BaseObject, $existingPath.PSObject.BaseObject, [IntPtr]::Zero))) {
                return $false
            }
            # NTFS allows a writer sharing DELETE to open a different stream on the staged inode.
            $stream = [IO.File]::Open("$($backup):late", 'CreateNew', 'Write', 'ReadWrite,Delete')
            try { $stream.Write([byte[]](17, 18, 19)) } finally { $stream.Dispose() }
            return $true
        }.GetNewClosure()
        $callback = [Func[string,string,bool]]$injectStream
        $start = $script:Native.GetMethod('ReplaceWithHardlinkCore', $flags)
        $arguments = @($target, $keeper, $backup, $digest, $prior.InodeKey) | ForEach-Object { $_.PSObject.BaseObject }
        { $start.Invoke($null, ($arguments + @($null, $null, $null, $null, $callback))) } |
            Should -Throw -ExpectedMessage '*SAFETY_ABORT_DRIFT*'
        $script:Native::GetIdentity($target).InodeKey | Should -BeExactly $prior.InodeKey
        $script:Native::GetIdentity($keeper).NumberOfLinks | Should -Be 1
        [Convert]::ToHexString([IO.File]::ReadAllBytes("$($target):late")) | Should -BeExactly '111213'
        $script:Native::HashFile($target, $false).SHA256 | Should -BeExactly $digest
        [IO.File]::Exists($backup) | Should -BeFalse
    }

    It 'refuses a timestamp change even with matching bytes and inode at final native verification' {
        $prior = $script:Native::GetIdentity($target)
        $canonical = $script:Native::GetIdentity($keeper)
        [IO.File]::SetLastWriteTimeUtc($target, [datetime]::UtcNow.AddDays(-1))
        { $script:Native::MoveVerifiedFile($target, $backup, $digest, $prior.InodeKey, [string[]]@($target),
            $prior.LastWriteTimeUtcTicks) } | Should -Throw -ExpectedMessage '*SAFETY_ABORT_DRIFT*'
        { $script:Native::ReplaceWithHardlinkAtomic($target, $keeper, $backup, $digest,
            $prior.InodeKey, $canonical.InodeKey, [string[]]@($keeper), $prior.LastWriteTimeUtcTicks,
            $canonical.LastWriteTimeUtcTicks) } | Should -Throw -ExpectedMessage '*SAFETY_ABORT_DRIFT*'
        $prior = $script:Native::GetIdentity($target)
        [IO.File]::SetLastWriteTimeUtc($keeper, [datetime]::UtcNow.AddDays(-2))
        { $script:Native::ReplaceWithHardlinkAtomic($target, $keeper, $backup, $digest,
            $prior.InodeKey, $canonical.InodeKey, [string[]]@($keeper), $prior.LastWriteTimeUtcTicks,
            $canonical.LastWriteTimeUtcTicks) } | Should -Throw -ExpectedMessage '*SAFETY_ABORT_DRIFT*'
        $script:Native::GetIdentity($target).InodeKey | Should -BeExactly $prior.InodeKey
        [IO.File]::Exists($backup) | Should -BeFalse
    }

    It 'preserves both originals if a sibling backup path is already occupied' {
        $prior = $script:Native::GetIdentity($target)
        [IO.File]::WriteAllText($backup, 'other data')
        { $script:Native::ReplaceWithHardlinkAtomic($target, $keeper, $backup, $digest) } | Should -Throw
        $script:Native::GetIdentity($target).InodeKey | Should -BeExactly $prior.InodeKey
        $script:Native::GetIdentity($keeper).NumberOfLinks | Should -Be 1
        [IO.File]::ReadAllText($backup) | Should -BeExactly 'other data'
    }

    It 'checks the actual open file handle before appending to a journal' {
        $stream = [IO.File]::Open($target, 'Open', 'ReadWrite', 'Read')
        try { $script:Native::AssertSingleLink($stream.SafeFileHandle) } finally { $stream.Dispose() }
        $null = New-Item -ItemType HardLink -Path $backup -Target $target
        $stream = [IO.File]::Open($target, 'Open', 'ReadWrite', 'Read')
        try {
            { $script:Native::AssertSingleLink($stream.SafeFileHandle) } | Should -Throw -ExpectedMessage '*SAFETY_ABORT*'
        } finally { $stream.Dispose() }
        $script:Native::HashFile($backup, $false).SHA256 | Should -BeExactly $digest
    }

    It 'rejects a junction ancestor for identity lookups and moves, even with a valid file digest' {
        $destination = Join-Path $caseRoot 'folder'
        $aliasPath = Join-Path $caseRoot 'alias'
        $null = [IO.Directory]::CreateDirectory($destination)
        $null = New-Item -ItemType Junction -Path $aliasPath -Target $destination
        try {
            $prior = $script:Native::GetIdentity($target)
            $aliasTarget = Join-Path $aliasPath 'target.bin'
            { $script:Native::MoveVerifiedFile($target, $aliasTarget, $digest, $prior.InodeKey) } |
                Should -Throw -ExpectedMessage '*Unsafe directory*'
            [IO.File]::Copy($keeper, (Join-Path $destination 'target.bin'))
            { $script:Native::GetIdentity($aliasTarget) } | Should -Throw -ExpectedMessage '*Unsafe directory*'
            [IO.File]::Exists($target) | Should -BeTrue
        } finally { [IO.Directory]::Delete($aliasPath) }
    }

    It 'rejects a wildcard before treating it as a literal metadata request' {
        { $script:Native::GetMetadata([IO.Path]::Combine($caseRoot, '*.bin')) } |
            Should -Throw -ExpectedMessage '*Wildcard*'
    }

    It 'pins an empty directory and its ancestors until a verified directory lease closes' {
        $parent = Join-Path $caseRoot 'parent'
        $directory = Join-Path $parent 'empty'
        $null = [IO.Directory]::CreateDirectory($directory)
        $identity = $script:Native::GetDirectoryInodeKey("$directory\")
        $lease = $script:Native::OpenVerifiedDirectory($directory, $identity)
        try {
            { [IO.Directory]::Move($directory, "$directory-renamed") } | Should -Throw
            { [IO.Directory]::Move($parent, "$parent-renamed") } | Should -Throw
            $script:Native::GetDirectoryInodeKey($directory) | Should -BeExactly $identity
        } finally { $lease.Dispose() }
        [IO.Directory]::Move($directory, "$directory-renamed")
        $script:Native::GetDirectoryInodeKey("$directory-renamed") | Should -BeExactly $identity
    }

    It 'can pin a directory without listing it and refuses to guess about inaccessible children' {
        if (!('DedupMaster.Tests.DirectoryAccess' -as [type])) {
            Add-Type -Path (Join-Path $PSScriptRoot 'fixtures/DirectoryAccess.cs')
        }
        $parent = Join-Path $caseRoot 'traverse'
        $directory = Join-Path $parent 'empty'
        $null = [IO.Directory]::CreateDirectory($directory)
        $identity = $script:Native::GetDirectoryInodeKey($parent)
        $folder = [IO.DirectoryInfo]::new($parent)
        $acl = [IO.FileSystemAclExtensions]::GetAccessControl($folder)
        $initial = $acl.GetSecurityDescriptorBinaryForm()
        $principal = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $principal, [Security.AccessControl.FileSystemRights]::ListDirectory, 'Deny'))
        try {
            [IO.FileSystemAclExtensions]::SetAccessControl($folder, $acl)
            [DedupMaster.Tests.DirectoryAccess]::WithoutPrivileges({
                $denied = { [IO.Directory]::GetDirectories($parent) } | Should -Throw -PassThru
                $denied.Exception.GetBaseException() | Should -BeOfType ([UnauthorizedAccessException])
                $lease = $script:Native::OpenVerifiedDirectory($parent, $identity)
                try {
                    { [IO.Directory]::Move($parent, "$parent-renamed") } | Should -Throw
                    { $script:Native::GetDirectoryInodeKey($directory) } | Should -Throw
                }
                finally { $lease.Dispose() }
            })
        } finally {
            $acl.SetSecurityDescriptorBinaryForm($initial, [Security.AccessControl.AccessControlSections]::Access)
            [IO.FileSystemAclExtensions]::SetAccessControl($folder, $acl)
        }
        [IO.Directory]::GetDirectories($parent) | Should -Contain $directory
    }

    It 'refuses a duplicate held exclusively by another handle' {
        $lock = [IO.File]::Open($target, 'Open', 'ReadWrite', 'None')
        try {
            { $script:Native::ReplaceWithHardlinkAtomic($target, $keeper, $backup, $digest) } | Should -Throw
        } finally { $lock.Dispose() }
        [IO.File]::Exists($target) | Should -BeTrue
        [IO.File]::Exists($backup) | Should -BeFalse
        $script:Native::GetIdentity($target).NumberOfLinks | Should -Be 1
    }

    It 'refuses to discard an alternate data stream during hardlink replacement' {
        Set-Content -LiteralPath $target -Stream 'dedup-test' -Value 'must survive'
        { $script:Native::ReplaceWithHardlinkAtomic($target, $keeper, $backup, $digest) } |
            Should -Throw -ExpectedMessage '*Alternate data stream*'
        Get-Content -LiteralPath $target -Stream 'dedup-test' | Should -Be 'must survive'
        $script:Native::HasNamedStreams($target) | Should -BeTrue
        [IO.File]::Exists($backup) | Should -BeFalse
    }

    It 'refuses a handle-bound rename when its destination already exists' {
        [IO.File]::WriteAllBytes($backup, [byte[]](8,7))
        $prior = $script:Native::GetIdentity($target)
        { $script:Native::MoveVerifiedFile($target, $backup, $digest, $prior.InodeKey) } | Should -Throw
        $script:Native::GetIdentity($target).InodeKey | Should -BeExactly $prior.InodeKey
        [Convert]::ToHexString([IO.File]::ReadAllBytes($backup)) | Should -BeExactly '0807'
    }

    It 'refuses to merge files with different access rules' {
        $acl = Get-Acl -LiteralPath $target
        $principal = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $rule = [Security.AccessControl.FileSystemAccessRule]::new(
            $principal, [Security.AccessControl.FileSystemRights]::ExecuteFile, 'Deny')
        $acl.AddAccessRule($rule)
        Set-Acl -LiteralPath $target -AclObject $acl
        { $script:Native::ReplaceWithHardlinkAtomic($target, $keeper, $backup, $digest) } |
            Should -Throw -ExpectedMessage '*different owners, groups, or access rules*'
        [IO.File]::Exists($target) | Should -BeTrue
        [IO.File]::Exists($backup) | Should -BeFalse
    }

    It 'refuses a survivor whose actual NTFS peer count has reached 1023' {
        $create = $script:Native.GetMethod('CreateHardLinkW', [Reflection.BindingFlags]'Static,NonPublic')
        $existing = $keeper.PSObject.BaseObject
        for ($index = 1; $index -lt 1023; $index++) {
            $peer = [IO.Path]::Combine($caseRoot, "peer-$index")
            if (!$create.Invoke($null, @($peer, $existing, [IntPtr]::Zero))) {
                throw "NTFS refused fixture hardlink $index."
            }
        }
        $script:Native::GetIdentity($keeper).NumberOfLinks | Should -Be 1023
        $prior = $script:Native::GetIdentity($target)
        { $script:Native::ReplaceWithHardlinkAtomic($target, $keeper, $backup, $digest) } |
            Should -Throw -ExpectedMessage '*below 1023 links*'
        $script:Native::GetIdentity($target).InodeKey | Should -BeExactly $prior.InodeKey
        [IO.File]::Exists($backup) | Should -BeFalse
    }
}

Describe 'Core safety and persistence' {
    It 'keeps interactive live mode and audit exports disabled under WhatIf' {
        $state = Join-Path $TestDrive 'menu-preview-state'
        $reports = Join-Path $TestDrive 'menu-preview-reports'
        $launcher = Join-Path $PSScriptRoot '../DedupMaster.ps1'
        $choices = [Collections.Generic.Queue[string]]::new([string[]]@('l', '1', 'q'))
        Mock Read-Host -ModuleName DedupMasterPro { '' }
        Mock Read-Host -ModuleName DedupMasterPro { $choices.Dequeue() } -ParameterFilter { $Prompt -eq 'Select an action' }
        Mock Show-DedupConsoleDashboard -ModuleName DedupMasterPro {}

        (& $launcher -Mode Menu -StateDirectory $state -OutputDir $reports -Live -WhatIf 6>&1 | Out-String) |
            Should -Match 'Audit preview found'
        Should -Invoke Show-DedupConsoleDashboard -ModuleName DedupMasterPro -Times 3 -Exactly -ParameterFilter { -not $Live }
        Should -Invoke Read-Host -ModuleName DedupMasterPro -Times 0 -Exactly -ParameterFilter { $Prompt -ne 'Select an action' }
        $state | Should -Not -Exist
        $reports | Should -Not -Exist
    }

    It 'validates Configure inputs, resolves local relative paths, and honors WhatIf' {
        $state = Join-Path $TestDrive 'configure-preview'
        $launcher = Join-Path $PSScriptRoot '../DedupMaster.ps1'
        Push-Location -LiteralPath $TestDrive
        try {
            $preview = & $launcher -Mode Configure -StateDirectory $state -MinSizeMB 3 -Live -WhatIf -ProtectedPaths '.\archive','gdrive:/archive'
            [IO.Directory]::Exists($state) | Should -BeFalse
            $preview.MinSizeMB | Should -Be 3
            $preview.ProtectedPaths[0] | Should -Be (Join-Path $TestDrive 'archive')
            $preview.ProtectedPaths[1] | Should -BeExactly 'gdrive:archive'
            { & $launcher -Mode Configure -StateDirectory $state -DriveRemote 'gdrive:archive' } |
                Should -Throw -ExpectedMessage '*DriveRemote does not apply to mode Configure*'
        } finally { Pop-Location }
    }

    It 'rejects out-of-range file size thresholds before scanning or saving settings' {
        $state = Join-Path $TestDrive 'configure-invalid-size'
        $launcher = Join-Path $PSScriptRoot '../DedupMaster.ps1'
        foreach ($size in -0.1, 8796093022207.1, [double]::NaN, [double]::PositiveInfinity) {
            { & $launcher -Mode Configure -StateDirectory $state -MinSizeMB $size } |
                Should -Throw -ExpectedMessage '*MinSizeMB*'
            { Invoke-DedupMaster -Mode Configure -StateDirectory $state -MinSizeMB $size -Live -ExecutionToken EXECUTE } |
                Should -Throw -ExpectedMessage '*MinSizeMB*'
            { Invoke-DedupScan -LocalPaths $TestDrive -StateDirectory $state -MinSizeMB $size } |
                Should -Throw -ExpectedMessage '*MinSizeMB*'
            { Invoke-DedupAutoPilot -LocalPaths $TestDrive -StateDirectory $state -MinSizeMB $size -WhatIf } |
                Should -Throw -ExpectedMessage '*MinSizeMB*'
        }
        [IO.Directory]::Exists($state) | Should -BeFalse
    }

    It 'merges partial configuration updates and rejects an invalid protection schema' {
        $state = Join-Path $TestDrive 'configure-merge'
        $settings = Join-Path $state 'config.json'
        Invoke-DedupMaster -Mode Configure -StateDirectory $state -MinSizeMB 0.125 -Live -ExecutionToken EXECUTE | Out-Null
        $merged = Invoke-DedupMaster -Mode Configure -StateDirectory $state -LocalDeleteMode RecycleBin -Live -ExecutionToken EXECUTE
        $merged.MinSizeMB | Should -Be 0.125
        $merged.LocalDeleteMode | Should -Be 'RecycleBin'
        [IO.File]::WriteAllText($settings, '{"ProtectedPaths":{"Path":"C:/Important"}}')
        { Invoke-DedupMaster -Mode Configure -StateDirectory $state } | Should -Throw -ExpectedMessage '*Invalid ProtectedPaths*'
        [IO.File]::WriteAllText($settings, '[{"MinSizeMB": 12}]')
        { Invoke-DedupMaster -Mode Configure -StateDirectory $state } | Should -Throw -ExpectedMessage '*must contain a JSON object*'
    }

    It 'does not classify a large FAT32 disk as cloud using capacity alone' {
        InModuleScope DedupMasterPro {
            $disk = [pscustomobject]@{
                DeviceID = 'R:'; FileSystem = 'FAT32'; DriveType = 2; Size = 128GB
                VolumeName = 'USB storage'; ProviderName = $null
            }
            Test-DedupCloudVolume $disk | Should -BeFalse
            $disk.VolumeName = 'Google Drive Backup'
            Test-DedupCloudVolume $disk | Should -BeFalse
            $disk.ProviderName = 'Google DriveFS'
            Test-DedupCloudVolume $disk | Should -BeTrue
        }
    }

    It 'blocks offline and recall attributes and all sixteen cloud tags' {
        foreach ($attributes in 0x1000,0x40000,0x400000,0x400) {
            $script:Native::IsUnsafe($attributes, 0) | Should -BeTrue
        }
        for ($variant = 0; $variant -lt 16; $variant++) {
            $script:Native::IsUnsafe(0, ([uint32]2415919130 + $variant * 4096)) | Should -BeTrue
        }
        $script:Native::IsUnsafe(0, 0) | Should -BeFalse
        $offline = Join-Path $TestDrive 'offline.bin'
        [IO.File]::WriteAllText($offline, 'leave offline')
        [IO.File]::SetAttributes($offline, [IO.FileAttributes]::Offline)
        try {
            { $script:Native::HashFile($offline, $false) } | Should -Throw -ExpectedMessage '*Unsafe file attributes*'
        } finally { [IO.File]::SetAttributes($offline, [IO.FileAttributes]::Normal) }
    }

    It 'requires both live gates and never persists a live setting' {
        $state = Join-Path $TestDrive 'config'
        $configuration = Join-Path $state 'config.json'
        Invoke-DedupMaster -Mode Configure -StateDirectory $state -MinSizeMB 2 | Out-Null
        [IO.File]::Exists($configuration) | Should -BeFalse
        { Invoke-DedupMaster -Mode Configure -StateDirectory $state -MinSizeMB 2 -Live } |
            Should -Throw -ExpectedMessage '*SAFETY_ABORT*'
        [IO.File]::Exists($configuration) | Should -BeFalse
        Invoke-DedupMaster -Mode Configure -StateDirectory $state -MinSizeMB 2 -Live -ExecutionToken EXECUTE | Out-Null
        $saved = Get-Content -LiteralPath $configuration -Raw | ConvertFrom-Json -AsHashtable
        $saved.MinSizeMB | Should -Be 2
        $saved.Contains('DryRun') | Should -BeFalse
        $saved.Contains('Live') | Should -BeFalse
    }

    It 'recovers complete WAL records preceding a torn UTF-8 write' {
        InModuleScope DedupMasterPro -Parameters @{ State = $TestDrive } {
            param($State)
            $wal = New-DedupWal -StateDirectory $State
            [IO.File]::Exists($wal.Path) | Should -BeFalse
            $op = [guid]::NewGuid().ToString()
            Add-DedupWalRecord -Path $wal.Path -Record @{ Phase = 'INTENT'; OperationId = $op; Action = 'QuarantineLocal' }
            $stream = [IO.File]::Open($wal.Path, 'Append')
            try { $stream.Write([byte[]](123,34,255)) } finally { $stream.Dispose() }
            $records = @(Read-DedupWal -Path $wal.Path)
            $records.Count | Should -Be 1
            $records[0].OperationId | Should -BeExactly $op
            $records[0].Phase | Should -BeExactly 'INTENT'
            { Add-DedupWalRecord -Path $wal.Path -Record @{ Phase = 'FAILED'; OperationId = $op; Action = 'QuarantineLocal' } } |
                Should -Throw -ExpectedMessage '*incomplete tail*'
        }
    }

    It 'refuses a complete WAL record with an unsupported schema or non-UUID operation' {
        InModuleScope DedupMasterPro -Parameters @{ State = $TestDrive } {
            param($State)
            $wal = New-DedupWal -StateDirectory $State
            { Add-DedupWalRecord -Path $wal.Path -Record @{ Phase = 'INTENT'; OperationId = 'bad-id'; Action = 'QuarantineLocal' } } |
                Should -Throw -ExpectedMessage '*Invalid WAL record*'
            [IO.File]::Exists($wal.Path) | Should -BeFalse
            $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($wal.Path))
            $record = @{ SchemaVersion = 2; Phase = 'INTENT'; OperationId = [guid]::NewGuid().ToString(); Action = 'QuarantineLocal' }
            [IO.File]::WriteAllText($wal.Path, ((ConvertTo-Json -InputObject $record -Compress) + [char]10))
            { Read-DedupWal -Path $wal.Path } | Should -Throw -ExpectedMessage '*Invalid WAL record*'
        }
    }
}
