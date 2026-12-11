function Invoke-DedupAuditProcess {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments,
        [ValidateRange(1, 600)][int]$TimeoutSeconds = 30
    )

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $FilePath
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $startInfo.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)
    foreach ($argument in $Arguments) {
        $startInfo.ArgumentList.Add($argument)
    }

    $process = [System.Diagnostics.Process]::Start($startInfo)
    $deadline = [System.Threading.CancellationTokenSource]::new([timespan]::FromSeconds($TimeoutSeconds))
    try {
        $output = $process.StandardOutput.ReadToEndAsync($deadline.Token)
        $errorOutput = $process.StandardError.ReadToEndAsync($deadline.Token)
        $null = $process.WaitForExitAsync($deadline.Token).GetAwaiter().GetResult()
        [pscustomobject]@{
            ExitCode = $process.ExitCode
            StdOut = $output.WaitAsync($deadline.Token).GetAwaiter().GetResult().Trim()
            StdErr = $errorOutput.WaitAsync($deadline.Token).GetAwaiter().GetResult().Trim()
        }
    } catch {
        if ($deadline.IsCancellationRequested) {
            throw [TimeoutException]::new("$FilePath exceeded the $TimeoutSeconds second timeout.", $_.Exception)
        }
        throw
    } finally {
        try {
            if (-not $process.HasExited) { $process.Kill($true) }
        } catch [InvalidOperationException] {
            if (-not $process.HasExited) { throw }
        } finally {
            $process.Dispose()
            $deadline.Dispose()
        }
    }
}

function Find-DedupSmartCtl {
    $command = Get-Command -Name smartctl.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($command) { return $command.Source }

    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }) {
        $candidate = Join-Path $base 'smartmontools/bin/smartctl.exe'
        if ([System.IO.File]::Exists($candidate)) { return $candidate }
    }
}

function Get-DedupSmartCtlTelemetry {
    param([bool]$IsAdmin)

    $smartCtl = Find-DedupSmartCtl
    if (-not $smartCtl) { return [pscustomobject]@{ Status = '(smartctl not installed)'; Devices = @() } }
    if (-not $IsAdmin) {
        return [pscustomobject]@{ Status = 'Elevation required'; Executable = $smartCtl; Devices = @() }
    }

    try {
        $inventory = Invoke-DedupAuditProcess -FilePath $smartCtl -Arguments '--scan-open', '-j' -TimeoutSeconds 60
        $scan = $inventory.StdOut | ConvertFrom-Json -AsHashtable
        $devices = [System.Collections.Generic.List[object]]::new()
        foreach ($device in $scan['devices']) {
            if (-not $device['name']) { continue }
            $arguments = [System.Collections.Generic.List[string]]::new()
            $arguments.AddRange([string[]]@('-a', '-j'))
            if ($device['type']) { $arguments.AddRange([string[]]@('-d', $device['type'])) }
            $arguments.Add($device['name'])
            try {
                $probe = Invoke-DedupAuditProcess -FilePath $smartCtl -Arguments $arguments.ToArray() -TimeoutSeconds 45
                $data = $probe.StdOut | ConvertFrom-Json -AsHashtable -Depth 64
                if (-not $data) { throw "smartctl returned no JSON. $($probe.StdErr)" }
                $nvme = $data['nvme_smart_health_information_log']
                $temperature = $data['temperature']
                $ata = @()
                if ($data['ata_smart_attributes']) {
                    $ata = @($data['ata_smart_attributes']['table'])
                }
                $sectors = [ordered]@{}
                foreach ($attribute in $ata) {
                    if ($attribute['id'] -in 5, 197, 198) {
                        $sectors[[string]$attribute['id']] = $attribute['raw']['value']
                    }
                }
                $deviceReport = [ordered]@{
                    Device = $device['name']
                    Type = $device['type']
                    Protocol = $device['protocol']
                    ExitCode = $probe.ExitCode
                    Diagnostic = $probe.StdErr
                    Model = $data['model_name']
                    SerialNumber = $data['serial_number']
                    FirmwareVersion = $data['firmware_version']
                    TemperatureCelsius = if ($temperature) { $temperature['current'] } elseif ($nvme) { $nvme['temperature'] }
                    NvmePercentageUsed = if ($nvme) { $nvme['percentage_used'] }
                    NvmeMediaErrors = if ($nvme) { $nvme['media_errors'] }
                    AtaReallocatedSectors = $sectors['5']
                    AtaPendingSectors = $sectors['197']
                    AtaOfflineUncorrectable = $sectors['198']
                    SmartData = $data
                }
                $devices.Add([pscustomobject]$deviceReport)
            } catch {
                $devices.Add([pscustomobject]@{ Device = $device['name']; Error = $_.Exception.Message })
            }
        }
        [pscustomobject]@{
            Status = if ($inventory.ExitCode -eq 0) { 'Available' } else { 'Scan reported a nonzero exit status' }
            Executable = $smartCtl
            ScanExitCode = $inventory.ExitCode
            ScanDiagnostic = $inventory.StdErr
            Devices = $devices.ToArray()
        }
    } catch {
        [pscustomobject]@{ Status = $_.Exception.Message; Executable = $smartCtl; Devices = @() }
    }
}

function Get-DedupSmartTelemetry {
    param([object[]]$PhysicalDisks, [bool]$IsAdmin)

    $properties = @(
        'Temperature', 'TemperatureMax', 'Wear', 'PowerOnHours',
        'ReadErrorsTotal', 'ReadErrorsCorrected', 'ReadErrorsUncorrected',
        'WriteErrorsTotal', 'WriteErrorsCorrected', 'WriteErrorsUncorrected',
        'ReadLatencyMax', 'WriteLatencyMax', 'FlushLatencyMax'
    )
    $storage = foreach ($disk in $PhysicalDisks) {
        try {
            $counters = @($disk | Get-StorageReliabilityCounter -ErrorAction Stop)
            [pscustomobject]@{
                DeviceId = $disk.DeviceId
                SerialNumber = $disk.SerialNumber
                Status = if ($counters.Count) { 'Available' } else { 'No counters exposed' }
                Counters = @($counters | Select-Object -Property $properties)
            }
        } catch {
            [pscustomobject]@{
                DeviceId = $disk.DeviceId; SerialNumber = $disk.SerialNumber; Status = $_.Exception.Message; Counters = @()
            }
        }
    }

    $wmi = if ($IsAdmin) {
        try {
            $items = @(Get-CimInstance -Namespace root/wmi -ClassName MSStorageDriver_FailurePredictStatus -ErrorAction Stop |
                    Select-Object InstanceName, Active, PredictFailure, Reason)
            [pscustomobject]@{ Status = 'Available'; Devices = $items }
        } catch {
            [pscustomobject]@{ Status = $_.Exception.Message; Devices = @() }
        }
    } else {
        [pscustomobject]@{ Status = 'Elevation required'; Devices = @() }
    }

    [pscustomobject]@{
        StorageReliability = @($storage)
        WmiFailurePrediction = $wmi
        SmartCtl = Get-DedupSmartCtlTelemetry -IsAdmin $IsAdmin
    }
}
