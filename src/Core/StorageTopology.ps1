function Get-DedupLogicalDisk {
    try { Get-CimInstance -ClassName Win32_LogicalDisk -OperationTimeoutSec 15 }
    catch { throw "Cannot establish local volume safety from Win32_LogicalDisk: $_" }
}

function Get-DedupPhysicalDiskMatch {
    param([Parameter(Mandatory)]$Disk, [AllowEmptyCollection()][object[]]$Physical)

    # A bridge may expose the same serial for several units. Prefer a unique
    # identifier and never assume the storage provider's DeviceId is DiskNumber.
    foreach ($key in 'UniqueId','SerialNumber') {
        $identifier = ([string]$Disk.$key).Trim()
        if (!$identifier) { continue }
        $candidates = @($Physical | Where-Object { ([string]$_.$key).Trim() -eq $identifier })
        if ($candidates.Count -eq 1) { return $candidates[0] }
        if ($candidates.Count -gt 1) { return }
    }
}

function Get-DedupStorageTopology {
    param([string[]]$CloudRoots)
    if (!$PSBoundParameters.ContainsKey('CloudRoots')) { $CloudRoots = @(Get-DedupCloudRoots) }
    $notes = [Collections.Generic.List[string]]::new()
    $disks = @(try { Get-Disk } catch { $notes.Add("Get-Disk: $_") })
    $physical = @(try { Get-PhysicalDisk } catch { $notes.Add("Get-PhysicalDisk: $_") })
    $partitions = @(try { Get-Partition } catch { $notes.Add("Get-Partition: $_") })
    $logical = @(Get-DedupLogicalDisk)
    $volumes = @()
    $safeLetters = @($logical | Where-Object {
        $_.DriveType -in 2,3 -and "$($_.DeviceID)\" -notin $CloudRoots -and !(Test-DedupCloudVolume $_)
    } | ForEach-Object { "DriveLetter = '$($_.DeviceID)'" })
    if ($safeLetters.Count) {
        try { $volumes = @(Get-CimInstance -ClassName Win32_Volume -Filter ($safeLetters -join ' OR ') -OperationTimeoutSec 15) }
        catch { $notes.Add("Win32_Volume: $_") }
    }

    $drives = foreach ($device in $logical) {
        $letter = $device.DeviceID.TrimEnd(':')
        $path = "$($device.DeviceID)\"
        $cloud = $path -in $CloudRoots -or (Test-DedupCloudVolume $device)
        $partition = $partitions | Where-Object { [string]$_.DriveLetter -eq $letter } | Select-Object -First 1
        $disk = $null
        $media = $null
        if ($null -ne $partition) {
            $disk = $disks | Where-Object Number -EQ $partition.DiskNumber | Select-Object -First 1
        }
        if ($null -ne $disk) {
            $media = Get-DedupPhysicalDiskMatch -Disk $disk -Physical $physical
        }
        $volume = $volumes | Where-Object DriveLetter -EQ $device.DeviceID | Select-Object -First 1
        [pscustomobject]@{
            DriveLetter = $letter; Path = $path; IsCloud = $cloud
            VolumeLabel = $device.VolumeName; FileSystem = $device.FileSystem; DriveType = $device.DriveType
            FreeBytes = $device.FreeSpace; TotalBytes = $device.Size
            ClusterSize = $(if ($volume) { $volume.BlockSize })
            DiskNumber = $(if ($partition) { $partition.DiskNumber })
            PartitionNumber = $(if ($partition) { $partition.PartitionNumber })
            MediaType = $(if ($media) { [string]$media.MediaType } else { 'Unknown' })
            BusType = $(if ($disk) { [string]$disk.BusType } else { 'Unknown' })
            PhysicalDisk = $media
        }
    }
    return [pscustomobject]@{
        Drives = @($drives); Disks = $disks; PhysicalDisks = $physical; Partitions = $partitions
        Notes = @($notes)
    }
}
