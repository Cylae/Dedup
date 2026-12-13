function Invoke-DedupDriveTrash {
    param([Parameter(Mandatory)]$Target, [Parameter(Mandatory)][string]$Algorithm, [string[]]$CloudRoots)

    Assert-DedupRemoteEvidence -Entry $Target -Algorithm $Algorithm -CloudRoots $CloudRoots
    Remove-DedupDriveToTrash -Path $Target.FullPath -ExpectedId $Target.DriveId -CloudRoots $CloudRoots -Confirm:$false -WhatIf:$false
}
