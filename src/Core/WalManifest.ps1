function New-DedupWal {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'This function creates an in-memory session description without opening the WAL.')]
    param([string]$StateDirectory)
    $stamp = "$(Get-DedupTimestamp)_$([guid]::NewGuid().ToString('N'))"
    return [pscustomobject]@{
        SessionStamp = $stamp
        Path = [IO.Path]::Combine((Get-DedupStateDirectory $StateDirectory), 'manifests', "manifest_$stamp.jsonl")
    }
}

function Add-DedupWalRecord {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][Collections.IDictionary]$Record)
    $operation = [guid]::Empty
    if ($Record['Phase'] -cnotin 'INTENT','COMMITTED','FAILED','ABORTED' -or
        ![guid]::TryParse([string]$Record['OperationId'], [ref]$operation) -or $operation -eq [guid]::Empty -or
        $Record['Action'] -isnot [string] -or [string]::IsNullOrWhiteSpace($Record['Action'])) {
        throw 'Invalid WAL record.'
    }
    $entry = [ordered]@{ SchemaVersion = 1; TimestampUtc = [DateTime]::UtcNow.ToString('o') }
    foreach ($key in $Record.Keys) { $entry[$key] = $Record[$key] }
    $entry.SchemaVersion = 1
    $entry.OperationId = $operation.ToString()
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $bytes = $utf8.GetBytes((ConvertTo-Json -InputObject $entry -Depth 30 -Compress -WarningAction Stop) + "`n")
    if (!(Test-DedupLocalPath -Path $Path -AllowMissing)) { throw "SAFETY_ABORT: Unsafe WAL path: $Path" }
    $full = [DedupMaster.Native.DedupNativeV3]::LongPath($Path)
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($full))
    $parent = [IO.Path]::GetDirectoryName($full)
    $guard = [DedupMaster.Native.DedupNativeV3]::OpenVerifiedDirectory(
        $parent, [DedupMaster.Native.DedupNativeV3]::GetDirectoryInodeKey($parent))
    $stream = $null
    try {
        $stream = [IO.FileStream]::new($full, 'OpenOrCreate', 'ReadWrite', 'Read', 4096, 'WriteThrough')
        # A hardlink to a data file would turn an append into an out-of-scope write.
        [DedupMaster.Native.DedupNativeV3]::AssertSingleLink($stream.SafeFileHandle)
        if (!(Test-DedupLocalPath -Path $Path)) { throw "SAFETY_ABORT: WAL path changed: $Path" }
        if ($stream.Length -gt 0) {
            $null = $stream.Seek(-1, [IO.SeekOrigin]::End)
            if ($stream.ReadByte() -ne 10) { throw "WAL has an incomplete tail: $Path" }
        }
        $stream.Write($bytes)
        $stream.Flush($true)
    } finally {
        if ($stream) { $stream.Dispose() }
        $guard.Dispose()
    }
}

function Get-DedupWalPhase {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Records)
    $phases = @{}
    $intents = @{}
    foreach ($record in $Records) {
        $id = $record.OperationId
        if ($record.Phase -ceq 'INTENT') {
            if ($intents.ContainsKey($id)) { throw "SAFETY_ABORT: Duplicate WAL intent for $id." }
            $intents[$id] = $record
        } else {
            if ($phases[$id] -cne 'INTENT') { throw "SAFETY_ABORT: Unexpected terminal WAL record for $id." }
            # Outcomes may add results, but cannot change the approved operation.
            foreach ($name in 'Action','SourcePath','TargetPath','QuarantinePath','BackupPath','SurvivorPath',
                'SizeBytes','SHA256','MD5','TreeSha256','InodeKey','DriveId') {
                $expected = $intents[$id].PSObject.Properties[$name]
                $observed = $record.PSObject.Properties[$name]
                if (($null -eq $expected) -ne ($null -eq $observed) -or
                    ($expected -and ![string]::Equals([string]$expected.Value, [string]$observed.Value, [StringComparison]::Ordinal))) {
                    throw "SAFETY_ABORT: WAL $name conflicts with intent for $id."
                }
            }
        }
        $phases[$id] = $record.Phase
    }
    return $phases
}

function Read-DedupWal {
    param([Parameter(Mandatory)][string]$Path)
    if (!(Test-DedupLocalPath -Path $Path -CloudRoots @(Get-DedupCloudRoots))) {
        throw "SAFETY_ABORT: Unsafe or unavailable WAL path: $Path"
    }
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $stream = [IO.FileStream]::new([DedupMaster.Native.DedupNativeV3]::LongPath($Path), 'Open', 'Read', 'ReadWrite')
    try {
        # A crash can tear the last write. Only newline-terminated records authorize recovery.
        if ($stream.Length -eq 0) { return }
        $end = $stream.Length
        $null = $stream.Seek(-1, [IO.SeekOrigin]::End)
        if ($stream.ReadByte() -ne 10) {
            do {
                $end--
                if ($end -eq 0) { break }
                $null = $stream.Seek($end - 1, [IO.SeekOrigin]::Begin)
            } until ($stream.ReadByte() -eq 10)
            Write-Verbose "Ignoring torn WAL tail in $Path"
        }
        $stream.Position = 0
        $lineStream = [IO.MemoryStream]::new()
        try {
            $buffer = [byte[]]::new(65536)
            while ($stream.Position -lt $end) {
                $count = [int][Math]::Min($buffer.Length, $end - $stream.Position)
                $stream.ReadExactly($buffer, 0, $count)
                $offset = 0
                while ($offset -lt $count) {
                    $newline = [array]::IndexOf($buffer, [byte]10, $offset, ($count - $offset))
                    if ($newline -lt 0) {
                        $lineStream.Write($buffer, $offset, ($count - $offset))
                        break
                    }
                    $lineStream.Write($buffer, $offset, ($newline - $offset))
                    $offset = $newline + 1
                    if ($lineStream.Length -eq 0) { continue }
                    $line = $utf8.GetString($lineStream.GetBuffer(), 0, [int]$lineStream.Length)
                    $lineStream.SetLength(0)
                    Assert-DedupJsonKey -Json $line -Kind WAL
                    $record = ConvertFrom-Json -InputObject $line -AsHashtable -Depth 30 -NoEnumerate
                    $operation = [guid]::Empty
                    if ($record -isnot [Collections.IDictionary] -or $record['SchemaVersion'] -ne 1 -or
                        $record['Phase'] -cnotin 'INTENT','COMMITTED','FAILED','ABORTED' -or
                        ![guid]::TryParse([string]$record['OperationId'], [ref]$operation) -or $operation -eq [guid]::Empty -or
                        $record['Action'] -isnot [string] -or [string]::IsNullOrWhiteSpace($record['Action'])) {
                        throw "Invalid WAL record in $Path"
                    }
                    $record['OperationId'] = $operation.ToString()
                    [pscustomobject]$record
                }
            }
        } finally { $lineStream.Dispose() }
    } finally { $stream.Dispose() }
}
