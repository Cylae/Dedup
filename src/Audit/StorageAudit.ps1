function Format-DedupIecSize {
    param([AllowNull()][object]$Bytes)

    if ($null -eq $Bytes) { return 'Unavailable' }
    if ($Bytes -ge 1TB) { return ('{0:N3} TiB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N3} GiB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N3} MiB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N3} KiB' -f ($Bytes / 1KB)) }
    '{0:N0} bytes' -f $Bytes
}

function Invoke-DedupAuditQuery {
    param([scriptblock]$Query)

    try {
        $records = @(& $Query)
        [pscustomobject]@{ Status = if ($records.Count) { 'Available' } else { 'No records' }; Records = $records }
    } catch {
        [pscustomobject]@{ Status = $_.Exception.Message; Records = @() }
    }
}

function Get-DedupAuditSystemContext {
    $now = [DateTimeOffset]::Now
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = [System.Security.Principal.WindowsPrincipal]::new($identity)
        $elevated = $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } finally {
        $identity.Dispose()
    }
    $os = Invoke-DedupAuditQuery {
        Get-CimInstance Win32_OperatingSystem -ErrorAction Stop | Select-Object Caption, Version, BuildNumber, OSArchitecture
    }
    $board = Invoke-DedupAuditQuery {
        Get-CimInstance Win32_BaseBoard -ErrorAction Stop | Select-Object Manufacturer, Product, Version, SerialNumber
    }
    $cpu = Invoke-DedupAuditQuery {
        Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object Name, Manufacturer, NumberOfCores, NumberOfLogicalProcessors
    }
    $memory = Invoke-DedupAuditQuery {
        Get-CimInstance Win32_ComputerSystem -ErrorAction Stop | Select-Object -ExpandProperty TotalPhysicalMemory
    }
    $ram = $null
    if ($memory.Records.Count) { $ram = [uint64]$memory.Records[0] }
    [pscustomobject]@{
        TimestampUtc = $now.UtcDateTime.ToString('o')
        TimestampLocal = $now.ToString('o')
        IsAdmin = $elevated
        OS = $os
        Motherboard = $board
        CPU = $cpu
        RamBytes = $ram
        RamGiB = if ($null -ne $ram) { $ram / 1GB }
        PowerShellVersion = $PSVersionTable.PSVersion.ToString()
    }
}

function Get-DedupAuditPhysicalDisk {
    param([object]$Disk)

    $fields = @(
        'DeviceId', 'UniqueId', 'FriendlyName', 'Model', 'SerialNumber', 'FirmwareVersion', 'PhysicalLocation',
        @{ Name = 'MediaType'; Expression = { [string]$_.MediaType } },
        @{ Name = 'BusType'; Expression = { [string]$_.BusType } },
        @{ Name = 'HealthStatus'; Expression = { [string]$_.HealthStatus } },
        @{ Name = 'SpindleSpeedRpm'; Expression = { $_.SpindleSpeed } },
        @{ Name = 'LogicalSectorBytes'; Expression = { $_.LogicalSectorSize } },
        @{ Name = 'PhysicalSectorBytes'; Expression = { $_.PhysicalSectorSize } },
        @{ Name = 'SizeBytes'; Expression = { $_.Size } },
        @{ Name = 'SizeIec'; Expression = { Format-DedupIecSize $_.Size } }
    )
    $Disk | Select-Object -Property $fields
}

function Get-DedupAuditDiskUsage {
    param([object]$Disk, [object[]]$Partitions)

    $gaps = [System.Collections.Generic.List[object]]::new()
    [uint64]$cursor = 0
    [uint64]$allocated = 0
    foreach ($partition in $Partitions | Sort-Object Offset) {
        [uint64]$start = $partition.Offset
        [uint64]$end = $start + $partition.Size
        if ($start -gt $cursor) {
            $gaps.Add([pscustomobject]@{ OffsetBytes = $cursor; SizeBytes = $start - $cursor; SizeIec = Format-DedupIecSize ($start - $cursor) })
        }
        if ($end -gt $cursor) {
            $allocated += $end - [Math]::Max($cursor, $start)
            $cursor = $end
        }
    }
    if ($Disk.Size -gt $cursor) {
        $gaps.Add([pscustomobject]@{ OffsetBytes = $cursor; SizeBytes = $Disk.Size - $cursor; SizeIec = Format-DedupIecSize ($Disk.Size - $cursor) })
    }
    $sectorFormat = switch ("$($Disk.LogicalSectorSize)/$($Disk.PhysicalSectorSize)") {
        '512/4096' { '512e' }
        '4096/4096' { '4Kn' }
        '512/512' { '512n' }
        default { 'See reported sector sizes' }
    }
    [pscustomobject]@{
        DiskNumber = $Disk.Number
        FriendlyName = $Disk.FriendlyName
        UniqueId = $Disk.UniqueId
        SerialNumber = $Disk.SerialNumber
        PartitionStyle = [string]$Disk.PartitionStyle
        BusType = [string]$Disk.BusType
        HealthStatus = [string]$Disk.HealthStatus
        LogicalSectorBytes = $Disk.LogicalSectorSize
        PhysicalSectorBytes = $Disk.PhysicalSectorSize
        SectorFormat = $sectorFormat
        SizeBytes = $Disk.Size
        SizeIec = Format-DedupIecSize $Disk.Size
        PartitionedBytes = if ($Partitions.Count -or $Disk.PartitionStyle -eq 'RAW') { $allocated }
        PartitionedIec = if ($Partitions.Count -or $Disk.PartitionStyle -eq 'RAW') { Format-DedupIecSize $allocated }
        LargestFreeExtentBytes = $Disk.LargestFreeExtent
        LargestFreeExtentIec = Format-DedupIecSize $Disk.LargestFreeExtent
        OutsidePartitionExtents = @(if ($Partitions.Count -or $Disk.PartitionStyle -eq 'RAW') { $gaps.ToArray() })
    }
}

function Get-DedupAuditVirtualDiskMap {
    $map = @{}
    $query = Invoke-DedupAuditQuery { Get-VirtualDisk -ErrorAction Stop }
    $details = foreach ($virtual in $query.Records) {
        $logical = Invoke-DedupAuditQuery { Get-Disk -VirtualDisk $virtual -ErrorAction Stop }
        $physical = Invoke-DedupAuditQuery { Get-PhysicalDisk -VirtualDisk $virtual -ErrorAction Stop }
        $members = @($physical.Records | ForEach-Object { Get-DedupAuditPhysicalDisk -Disk $_ })
        foreach ($disk in $logical.Records) { $map[$disk.Number] = $members }
        [pscustomobject]@{
            FriendlyName = $virtual.FriendlyName
            UniqueId = $virtual.UniqueId
            LogicalDiskNumbers = @($logical.Records | ForEach-Object Number)
            LogicalAssociationStatus = $logical.Status
            PhysicalAssociationStatus = $physical.Status
            PhysicalDisks = $members
        }
    }
    [pscustomobject]@{ Status = $query.Status; Records = @($details); Map = $map }
}

function Get-DedupAuditTopology {
    param([object]$Topology)

    $virtual = Get-DedupAuditVirtualDiskMap
    $physical = @($Topology.PhysicalDisks | ForEach-Object { Get-DedupAuditPhysicalDisk -Disk $_ })
    $volumes = foreach ($volume in $Topology.Drives) {
        $members = @()
        $association = 'No physical disk association'
        if ($volume.IsCloud) {
            $association = 'Cloud mount excluded'
        } elseif ($null -ne $volume.DiskNumber -and $virtual.Map.ContainsKey($volume.DiskNumber)) {
            $members = @($virtual.Map[$volume.DiskNumber])
            $association = if ($members.Count) { 'MSFT_VirtualDisk to MSFT_PhysicalDisk association' } else { 'Virtual disk members unavailable' }
        } elseif ($volume.PhysicalDisk) {
            $members = @($volume.PhysicalDisk | ForEach-Object { Get-DedupAuditPhysicalDisk -Disk $_ })
            $association = 'Storage provider disk identity'
        }
        [pscustomobject]@{
            DriveLetter = $volume.DriveLetter
            VolumeLabel = $volume.VolumeLabel
            FileSystem = $volume.FileSystem
            ClusterBytes = $volume.ClusterSize
            DriveType = $volume.DriveType
            IsCloud = $volume.IsCloud
            FreeBytes = $volume.FreeBytes
            FreeIec = Format-DedupIecSize $volume.FreeBytes
            TotalBytes = $volume.TotalBytes
            TotalIec = Format-DedupIecSize $volume.TotalBytes
            PartitionNumber = $volume.PartitionNumber
            DiskNumber = $volume.DiskNumber
            MediaType = $volume.MediaType
            BusType = $volume.BusType
            PhysicalAssociation = $association
            PhysicalDisks = $members
        }
    }
    $partitions = foreach ($partition in $Topology.Partitions) {
        [pscustomobject]@{
            DiskNumber = $partition.DiskNumber
            PartitionNumber = $partition.PartitionNumber
            DriveLetter = [string]$partition.DriveLetter -replace '\x00', ''
            Type = $partition.Type
            GptType = $partition.GptType
            MbrType = $partition.MbrType
            OffsetBytes = $partition.Offset
            Offset_MiB = $partition.Offset / 1MB
            AlignedTo4KiB = $partition.Offset % 4096 -eq 0
            SizeBytes = $partition.Size
            SizeIec = Format-DedupIecSize $partition.Size
            AccessPaths = @($partition.AccessPaths)
        }
    }
    $disks = foreach ($disk in $Topology.Disks) {
        Get-DedupAuditDiskUsage -Disk $disk -Partitions @($Topology.Partitions | Where-Object DiskNumber -EQ $disk.Number)
    }
    [pscustomobject]@{
        LogicalVolumes = @($volumes)
        VirtualDisks = [pscustomobject]@{ Status = $virtual.Status; Records = $virtual.Records }
        PhysicalDisks = $physical
        Disks = @($disks)
        Partitions = @($partitions)
        Notes = @($Topology.Notes)
    }
}

function Get-DedupAuditDeviceInventory {
    Invoke-DedupAuditQuery {
        foreach ($device in Get-CimInstance Win32_PnPEntity -ErrorAction Stop) {
            $usb = $device.PNPDeviceID -match '^(USB|USBSTOR)\\' -or
                $device.Service -in 'UASPStor', 'USBSTOR', 'USBHUB', 'USBHUB3' -or
                $device.Name -match '(?i)\b(USB|UASP)\b.*(hub|bridge|storage)'
            if (-not $usb -and $device.PNPClass -notin 'SCSIAdapter', 'DiskDrive', 'HDC', 'MTD', 'VolumeSnapshot') { continue }
            $mode = switch ($device.Service) {
                'UASPStor' { 'UASP' }
                'USBSTOR' { 'BOT' }
                default { $null }
            }
            $bridgeVendor = switch -Regex ($device.PNPDeviceID) {
                'VID_174C' { 'ASMedia' }
                'VID_0BDA' { 'Realtek' }
                'VID_152D' { 'JMicron' }
            }
            [pscustomobject]@{
                Class = $device.PNPClass
                Name = $device.Name
                Manufacturer = $device.Manufacturer
                PnpDeviceId = $device.PNPDeviceID
                Service = $device.Service
                UsbRelated = $usb
                UsbVendorIdName = $bridgeVendor
                UsbStorageMode = $mode
                Status = $device.Status
                ConfigManagerErrorCode = $device.ConfigManagerErrorCode
            }
        }
    }
}

function Get-DedupAuditSystemCommand {
    param([string]$Name, [string[]]$Arguments)

    try {
        Invoke-DedupAuditProcess -FilePath (Join-Path ([System.Environment]::SystemDirectory) $Name) -Arguments $Arguments
    } catch {
        [pscustomobject]@{ ExitCode = $null; StdOut = ''; StdErr = $_.Exception.Message }
    }
}

function Get-DedupAuditRootListing {
    param([object[]]$Volumes, [string[]]$CloudRoots)

    $roots = $CloudRoots
    foreach ($volume in $Volumes) {
        if ($volume.IsCloud -or $volume.DriveType -ne 3) { continue }
        $root = $volume.Path
        $errors = [System.Collections.Generic.List[string]]::new()
        $query = Invoke-DedupAuditQuery {
            if (-not (Test-DedupLocalPath -Path $root -CloudRoots $roots)) { return }
            $longRoot = [DedupMaster.Native.DedupNativeV3]::LongPath($root)
            :entries foreach ($entry in [System.IO.DirectoryInfo]::new($longRoot).EnumerateFileSystemInfos()) {
                try {
                    foreach ($cloudRoot in $roots) {
                        if (Test-DedupPathPrefix -Path $entry.FullName -Prefix $cloudRoot -Source Local) { continue entries }
                    }
                    $meta = [DedupMaster.Native.DedupNativeV3]::GetMetadata($entry.FullName)
                    if ([DedupMaster.Native.DedupNativeV3]::IsUnsafe([uint32]$meta.Attributes, [uint32]$meta.ReparseTag)) { continue }
                    $isDirectory = ($meta.Attributes -band [System.IO.FileAttributes]::Directory) -ne 0
                    [pscustomobject]@{
                        Name = $entry.Name
                        Type = if ($isDirectory) { 'Directory' } else { 'File' }
                        SizeBytes = if (-not $isDirectory) { $meta.SizeBytes }
                        SizeIec = if (-not $isDirectory) { Format-DedupIecSize $meta.SizeBytes }
                    }
                } catch {
                    $errors.Add("$($entry.Name) - $($_.Exception.Message)")
                }
            }
        }
        [pscustomobject]@{
            Root = $root
            Status = $query.Status
            Errors = $errors.ToArray()
            Entries = @($query.Records | Sort-Object Name)
        }
    }
}

function Get-DedupAuditOverhead {
    param([bool]$IsAdmin, [string[]]$CloudRoots)

    $files = foreach ($name in 'pagefile.sys', 'hiberfil.sys', 'swapfile.sys') {
        $path = Join-Path "$env:SystemDrive\" $name
        $query = Invoke-DedupAuditQuery {
            if (Test-DedupLocalPath -Path $path -CloudRoots $CloudRoots) {
                [DedupMaster.Native.DedupNativeV3]::GetMetadata($path).SizeBytes
            }
        }
        $reportedBytes = if ($query.Records.Count) { $query.Records[0] }
        [pscustomobject]@{ Path = $path; Status = $query.Status; SizeBytes = $reportedBytes; SizeIec = Format-DedupIecSize $reportedBytes }
    }
    [pscustomobject]@{
        Files = @($files)
        PageFileUsage = Invoke-DedupAuditQuery {
            Get-CimInstance Win32_PageFileUsage -ErrorAction Stop | ForEach-Object {
                [pscustomobject]@{
                    Name = $_.Name
                    AllocatedBytes = [uint64]$_.AllocatedBaseSize * 1MB
                    AllocatedMiB = $_.AllocatedBaseSize
                    CurrentUsageBytes = [uint64]$_.CurrentUsage * 1MB
                    CurrentUsageMiB = $_.CurrentUsage
                    PeakUsageBytes = [uint64]$_.PeakUsage * 1MB
                    PeakUsageMiB = $_.PeakUsage
                }
            }
        }
        ShadowStorage = if ($IsAdmin) { Get-DedupAuditSystemCommand -Name vssadmin.exe -Arguments list, shadowstorage } else { 'Elevation required' }
        Shadows = if ($IsAdmin) { Get-DedupAuditSystemCommand -Name vssadmin.exe -Arguments list, shadows } else { 'Elevation required' }
        DriveFs = Get-DedupDriveFsCacheInventory -CloudRoots $CloudRoots
    }
}

function Write-DedupAuditTextSection {
    param([System.Text.StringBuilder]$Text, [string]$Heading, [object[]]$InputObject, [string[]]$Property)

    [void]$Text.AppendLine()
    [void]$Text.AppendLine($Heading)
    [void]$Text.AppendLine('-' * $Heading.Length)
    if (-not $InputObject) {
        [void]$Text.AppendLine('(no records)')
    } elseif ($Property) {
        [void]$Text.Append(($InputObject | Format-Table -Property $Property -Wrap | Out-String -Width 280))
    } else {
        [void]$Text.Append(($InputObject | Format-List | Out-String -Width 280))
    }
}

function ConvertTo-DedupAuditText {
    param([object]$Report)

    $text = [System.Text.StringBuilder]::new()
    [void]$text.AppendLine('DedupMaster Pro 3.0 - Windows Storage Audit')
    $system = $Report.System
    Write-DedupAuditTextSection -Text $text -Heading 'System context' -InputObject @(
        $system | Select-Object TimestampUtc, TimestampLocal, IsAdmin, RamBytes, RamGiB, PowerShellVersion
        $system.OS.Records
        $system.Motherboard.Records
        $system.CPU.Records
    )
    $topology = $Report.Topology
    Write-DedupAuditTextSection -Text $text -Heading 'Logical-to-physical topology' -InputObject $topology.LogicalVolumes -Property @(
        'DriveLetter', 'VolumeLabel', 'FileSystem', 'ClusterBytes', 'FreeIec', 'TotalIec', 'PartitionNumber',
        'DiskNumber', 'MediaType', 'BusType', 'PhysicalAssociation', 'PhysicalDisks'
    )
    foreach ($issue in $topology.Notes) { [void]$text.AppendLine($issue) }
    Write-DedupAuditTextSection -Text $text -Heading 'Physical disks' -InputObject $topology.PhysicalDisks
    Write-DedupAuditTextSection -Text $text -Heading "Virtual disk associations ($($topology.VirtualDisks.Status))" -InputObject $topology.VirtualDisks.Records
    Write-DedupAuditTextSection -Text $text -Heading 'Disks and partition extents' -InputObject $topology.Disks
    foreach ($disk in $topology.Disks) {
        Write-DedupAuditTextSection -Text $text -Heading "Disk $($disk.DiskNumber) space outside partition extents" -InputObject $disk.OutsidePartitionExtents -Property OffsetBytes, SizeBytes, SizeIec
    }
    Write-DedupAuditTextSection -Text $text -Heading 'Detailed partitions' -InputObject $topology.Partitions
    Write-DedupAuditTextSection -Text $text -Heading 'Storage reliability counters' -InputObject $Report.Smart.StorageReliability
    foreach ($disk in $Report.Smart.StorageReliability) {
        if ($disk.Counters.Count) {
            Write-DedupAuditTextSection -Text $text -Heading "Device $($disk.DeviceId) reliability values" -InputObject $disk.Counters
        }
    }
    Write-DedupAuditTextSection -Text $text -Heading "WMI failure prediction ($($Report.Smart.WmiFailurePrediction.Status))" -InputObject $Report.Smart.WmiFailurePrediction.Devices
    Write-DedupAuditTextSection -Text $text -Heading "smartctl ($($Report.Smart.SmartCtl.Status))" -InputObject @(
        $Report.Smart.SmartCtl.Devices | Select-Object -Property * -ExcludeProperty SmartData
    )
    Write-DedupAuditTextSection -Text $text -Heading "Storage controllers and USB devices ($($Report.Devices.Status))" -InputObject $Report.Devices.Records -Property @(
        'Class', 'Name', 'Manufacturer', 'PnpDeviceId', 'Service', 'UsbVendorIdName', 'UsbStorageMode', 'Status'
    )
    foreach ($field in 'MountPoints', 'BitLocker', 'StoragePools', 'Trim') {
        $section = $Report.VolumeServices.$field
        if ($section.PSObject.Properties['Records']) {
            Write-DedupAuditTextSection -Text $text -Heading "$field ($($section.Status))" -InputObject $section.Records
        } else {
            Write-DedupAuditTextSection -Text $text -Heading $field -InputObject @($section)
        }
    }
    Write-DedupAuditTextSection -Text $text -Heading 'System overhead' -InputObject $Report.Overhead.Files
    Write-DedupAuditTextSection -Text $text -Heading "Pagefile usage ($($Report.Overhead.PageFileUsage.Status))" -InputObject $Report.Overhead.PageFileUsage.Records
    Write-DedupAuditTextSection -Text $text -Heading 'VSS shadow storage' -InputObject @($Report.Overhead.ShadowStorage)
    Write-DedupAuditTextSection -Text $text -Heading 'VSS shadows' -InputObject @($Report.Overhead.Shadows)
    Write-DedupAuditTextSection -Text $text -Heading 'Google DriveFS content caches' -InputObject $Report.Overhead.DriveFs.Caches
    foreach ($issue in $Report.Overhead.DriveFs.Errors) { [void]$text.AppendLine($issue) }
    foreach ($rootListing in $Report.Level1Roots) {
        Write-DedupAuditTextSection -Text $text -Heading "Level-1 entries on $($rootListing.Root) ($($rootListing.Status))" -InputObject $rootListing.Entries -Property Type, Name, SizeBytes, SizeIec
        foreach ($issue in $rootListing.Errors) { [void]$text.AppendLine($issue) }
    }
    $text.ToString()
}

function Write-DedupAuditFile {
    param([string]$Path, [string]$Content)

    $encoding = [System.Text.UTF8Encoding]::new($false, $true)
    $bytes = $encoding.GetBytes($Content)
    $file = [System.IO.File]::Open([DedupMaster.Native.DedupNativeV3]::LongPath($Path), 'CreateNew', 'Write', 'None')
    try { $file.Write($bytes, 0, $bytes.Length) } finally { $file.Dispose() }
}

function Invoke-StorageAudit {
    <#
    .SYNOPSIS
    Exports a read-only Windows storage audit to text and JSON.
    .DESCRIPTION
    Reads Windows storage topology, hardware telemetry, volume services,
    DriveFS cache sizes, and the first level of fixed local drives. The
    reports are written to the Desktop unless an output folder is supplied.
    WhatIf returns the collected snapshot without writing report files.
    .EXAMPLE
    Invoke-StorageAudit -OutputDir C:\Reports
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$OutputDir,
        [string]$StateDirectory,
        [System.Collections.IDictionary]$Config,
        [string[]]$CustomCloudExclusions
    )

    $scope = Get-DedupInspectionScope -StateDirectory $StateDirectory -Config $Config -CustomCloudExclusions $CustomCloudExclusions
    $cloudRoots = $scope.CloudRoots
    $reportTarget = if ($OutputDir) { $OutputDir } else { 'the Desktop' }
    $exportReports = $PSCmdlet.ShouldProcess($reportTarget, 'Export text and JSON storage audit reports')
    if ($exportReports) {
        $outputPath = Resolve-DedupOutputDirectory -OutputDir $OutputDir -CloudRoots $cloudRoots
    }
    $system = Get-DedupAuditSystemContext
    $topology = Get-DedupStorageTopology -CloudRoots $cloudRoots
    $bitLocker = if ($system.IsAdmin) {
        Invoke-DedupAuditQuery {
            foreach ($drive in $topology.Drives | Where-Object { -not $_.IsCloud -and $_.DriveType -in 2, 3 }) {
                Get-BitLockerVolume -MountPoint "$($drive.DriveLetter):" -ErrorAction Stop |
                    Select-Object MountPoint, VolumeType, VolumeStatus, ProtectionStatus, EncryptionPercentage, EncryptionMethod, LockStatus
            }
        }
    } else {
        [pscustomobject]@{ Status = 'Elevation required'; Records = @() }
    }
    $trim = Get-DedupAuditSystemCommand -Name fsutil.exe -Arguments behavior, query, DisableDeleteNotify
    $trimStates = foreach ($line in ($trim.StdOut -split '\r?\n')) {
        if ($line -match '^\s*(NTFS|ReFS)\s+DisableDeleteNotify\s*=\s*([01])\b') {
            [pscustomobject]@{ FileSystem = $Matches[1]; TrimEnabled = $Matches[2] -eq '0' }
        }
    }
    $snapshot = [pscustomobject]@{
        SchemaVersion = 3
        System = $system
        Topology = Get-DedupAuditTopology -Topology $topology
        Smart = Get-DedupSmartTelemetry -PhysicalDisks $topology.PhysicalDisks -IsAdmin $system.IsAdmin -CloudRoots $cloudRoots
        Devices = Get-DedupAuditDeviceInventory
        VolumeServices = [pscustomobject]@{
            MountPoints = Get-DedupAuditSystemCommand -Name mountvol.exe
            BitLocker = $bitLocker
            StoragePools = Invoke-DedupAuditQuery {
                Get-StoragePool -ErrorAction Stop | Select-Object FriendlyName, UniqueId, IsPrimordial,
                HealthStatus, OperationalStatus, @{ Name = 'SizeBytes'; Expression = { $_.Size } },
                @{ Name = 'SizeIec'; Expression = { Format-DedupIecSize $_.Size } },
                @{ Name = 'AllocatedBytes'; Expression = { $_.AllocatedSize } },
                @{ Name = 'AllocatedIec'; Expression = { Format-DedupIecSize $_.AllocatedSize } }
            }
            Trim = [pscustomobject]@{ ExitCode = $trim.ExitCode; States = @($trimStates); StdOut = $trim.StdOut; StdErr = $trim.StdErr }
        }
        Overhead = Get-DedupAuditOverhead -IsAdmin $system.IsAdmin -CloudRoots $cloudRoots
        Level1Roots = @(Get-DedupAuditRootListing -Volumes $topology.Drives -CloudRoots $cloudRoots)
    }

    if (!$exportReports) {
        return [pscustomobject]@{ TextPath = $null; JsonPath = $null; Snapshot = $snapshot }
    }

    $stamp = [DateTimeOffset]::UtcNow.ToString('yyyyMMddTHHmmssfffffffZ')
    $textPath = Join-Path $outputPath "Storage_Audit_$stamp.txt"
    $jsonPath = Join-Path $outputPath "Storage_Audit_$stamp.json"
    $text = ConvertTo-DedupAuditText -Report $snapshot
    $json = ConvertTo-Json -InputObject $snapshot -Depth 64
    New-DedupSafeDirectory -Path $outputPath -CloudRoots $cloudRoots
    $inode = [DedupMaster.Native.DedupNativeV3]::GetDirectoryInodeKey($outputPath)
    $lease = [DedupMaster.Native.DedupNativeV3]::OpenVerifiedDirectory($outputPath, $inode)
    try {
        Write-DedupAuditFile -Path $textPath -Content $text
        Write-DedupAuditFile -Path $jsonPath -Content ($json + [Environment]::NewLine)
    } finally {
        $lease.Dispose()
    }
    [pscustomobject]@{ TextPath = $textPath; JsonPath = $jsonPath; Snapshot = $snapshot }
}
