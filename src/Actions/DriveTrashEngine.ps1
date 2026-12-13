function Invoke-DedupDriveTrash {
    param([Parameter(Mandatory)]$Target, [Parameter(Mandatory)][string]$Algorithm)

    Assert-DedupRemoteEvidence -Entry $Target -Algorithm $Algorithm
    Remove-DedupDriveToTrash -Path $Target.FullPath -ExpectedId $Target.DriveId -Confirm:$false -WhatIf:$false
}
