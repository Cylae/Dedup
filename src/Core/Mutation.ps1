function Enter-DedupMutation {
    $gate = [Threading.Mutex]::new($false, 'Global\DedupMasterProV3Actions')
    try {
        try { $held = $gate.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $held = $true }
        if (!$held) { throw 'SAFETY_ABORT: Another mutation batch is already running.' }
        return $gate
    }
    catch { $gate.Dispose(); throw }
}

function Invoke-DedupJournaledOperation {
    param(
        [Parameter(Mandatory)]$Wal,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Record,
        [Parameter(Mandatory)][scriptblock]$Operation
    )

    $Record.Phase = 'INTENT'
    $Record.TimestampUtc = [DateTime]::UtcNow.ToString('o')
    Add-DedupWalRecord -Path $Wal.Path -Record $Record
    try { & $Operation }
    catch {
        $Record.Phase = if ($_.Exception.Message -match 'SAFETY_ABORT') { 'ABORTED' } else { 'FAILED' }
        $Record.TimestampUtc = [DateTime]::UtcNow.ToString('o')
        $Record.Error = $_.Exception.Message
        Add-DedupWalRecord -Path $Wal.Path -Record $Record
        throw
    }
    $Record.Phase = 'COMMITTED'
    $Record.TimestampUtc = [DateTime]::UtcNow.ToString('o')
    Add-DedupWalRecord -Path $Wal.Path -Record $Record
}
