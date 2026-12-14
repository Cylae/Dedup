function Write-DedupReportFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string[]]$CloudRoots,
        [AllowEmptyCollection()]$Data,
        [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None,
        [Parameter(Mandatory)][scriptblock]$Content
    )

    New-DedupSafeDirectory -Path ([IO.Path]::GetDirectoryName($Path)) -CloudRoots $CloudRoots
    if (!(Test-DedupLocalPath -Path $Path -CloudRoots $CloudRoots -AllowMissing)) {
        throw "SAFETY_ABORT: Unsafe report output path: $Path"
    }
    $full = [DedupMaster.Native.DedupNativeV3]::LongPath($Path)
    $temporary = "$full.$([guid]::NewGuid().ToString('N')).tmp"
    $stream = [IO.FileStream]::new($temporary, 'CreateNew', 'Write', 'None', 65536, 'WriteThrough')
    try {
        try {
            $writer = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new($false, $true), 65536, $true)
            try {
                $CancellationToken.ThrowIfCancellationRequested()
                & $Content $writer $Data $CancellationToken
                $CancellationToken.ThrowIfCancellationRequested()
                $writer.Flush()
                $stream.Flush($true)
            } finally { $writer.Dispose() }
        } finally { $stream.Dispose() }
        [IO.File]::Move($temporary, $full)
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}
