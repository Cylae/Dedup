function Get-DedupStateDirectory {
    param([string]$StateDirectory, [string[]]$CloudRoots)
    if (!$StateDirectory) {
        $appData = [Environment]::GetFolderPath('LocalApplicationData')
        if (!$appData) { throw 'No LocalApplicationData directory is configured. Specify -StateDirectory.' }
        $StateDirectory = [IO.Path]::Combine($appData, 'DedupMaster')
    }
    if (!$PSBoundParameters.ContainsKey('CloudRoots')) { $CloudRoots = @(Get-DedupCloudRoots) }
    $safe = Resolve-DedupLocalSafePath -Path $StateDirectory -CloudRoots $CloudRoots -AllowMissing
    if (!$safe) { throw "SAFETY_ABORT: State directory is on an excluded or unsafe path: $StateDirectory" }
    return $safe
}

function Assert-DedupStateScope {
    param([string]$StateDirectory, [string[]]$CloudRoots)
    $directory = Get-DedupStateDirectory -StateDirectory $StateDirectory -CloudRoots $CloudRoots
    foreach ($name in 'config.json','hash_cache.json','hash_cache.json.lock','last_scan_v3.json','manifests') {
        $path = [IO.Path]::Combine($directory, $name)
        if (!(Test-DedupLocalPath -Path $path -CloudRoots $CloudRoots -AllowMissing)) {
            throw "SAFETY_ABORT: State path is excluded or unsafe: $path"
        }
    }
}

function Resolve-DedupOutputDirectory {
    param([string]$OutputDir, [string[]]$CloudRoots)
    if (!$OutputDir) { $OutputDir = [Environment]::GetFolderPath('DesktopDirectory') }
    if (!$OutputDir) { throw 'No Desktop directory is configured. Specify -OutputDir.' }
    if (!$PSBoundParameters.ContainsKey('CloudRoots')) { $CloudRoots = @(Get-DedupCloudRoots) }
    $safe = Resolve-DedupLocalSafePath -Path $OutputDir -CloudRoots $CloudRoots -AllowMissing
    if (!$safe) { throw "SAFETY_ABORT: Choose an output directory on a safe local path: $OutputDir" }
    return $safe
}

function Get-DedupConfig {
    param([string]$StateDirectory, [string[]]$CustomCloudExclusions)
    $defaults = [ordered]@{
        MinSizeMB = 1.0; KeepPolicy = 'LocalFirst'; LocalDeleteMode = 'Quarantine'
        ProtectedPaths = @(); ExcludedExtensions = @(); CustomCloudExclusions = @()
    }
    $roots = @(Get-DedupCloudRoots -CustomCloudExclusions $CustomCloudExclusions)
    $directory = Get-DedupStateDirectory -StateDirectory $StateDirectory -CloudRoots $roots
    $path = [IO.Path]::Combine($directory, 'config.json')
    if (!(Test-DedupLocalPath -Path $path -CloudRoots $roots -AllowMissing)) { throw "SAFETY_ABORT: Unsafe config path: $path" }
    if ([IO.File]::Exists($path)) {
        $saved = Read-DedupJson -Path $path -Configuration
        if ($saved -isnot [Collections.IDictionary]) { throw 'config.json must contain a JSON object.' }
        foreach ($name in $saved.psbase.Keys) {
            if ($defaults.Contains($name)) { $defaults[$name] = $saved[$name] }
        }
    }
    if ($null -eq $defaults.MinSizeMB -or $defaults.MinSizeMB -is [bool]) { throw 'Invalid MinSizeMB in config.json.' }
    $defaults.MinSizeMB = [double]$defaults.MinSizeMB
    if ($defaults.MinSizeMB -lt 0 -or $defaults.MinSizeMB -gt 8796093022207 -or ![double]::IsFinite($defaults.MinSizeMB)) {
        throw 'Invalid MinSizeMB in config.json.'
    }
    if ($defaults.KeepPolicy -notin 'Newest','Oldest','LocalFirst','DriveFirst','ShortestPath') { throw 'Invalid KeepPolicy in config.json.' }
    if ($defaults.LocalDeleteMode -notin 'Quarantine','RecycleBin') { throw 'Invalid LocalDeleteMode in config.json.' }
    foreach ($name in 'ProtectedPaths','ExcludedExtensions','CustomCloudExclusions') {
        foreach ($value in $defaults[$name]) {
            if ($null -ne $value -and $value -isnot [string]) { throw "Invalid $name in config.json. Expected a list of strings." }
        }
    }
    $defaults.ProtectedPaths = @($defaults.ProtectedPaths | Where-Object { $_ })
    $defaults.ExcludedExtensions = @(ConvertTo-DedupExtension -Extensions $defaults.ExcludedExtensions)
    $defaults.CustomCloudExclusions = @($defaults.CustomCloudExclusions | Where-Object { $_ })
    return $defaults
}

function ConvertTo-DedupExtension {
    param([string[]]$Extensions)
    foreach ($extension in $Extensions) {
        if ([string]::IsNullOrWhiteSpace($extension)) { continue }
        '.' + $extension.Trim().TrimStart('.').ToLowerInvariant()
    }
}

function ConvertTo-DedupExtensions {
    # Kept internal for callers that normalize batches of extension settings.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'This private command normalizes a list and shares the existing module call contract.')]
    param([string[]]$Extensions)
    ConvertTo-DedupExtension -Extensions $Extensions
}

function Save-DedupConfig {
    param([Parameter(Mandatory)][Collections.IDictionary]$Changes, [string]$StateDirectory)
    $directory = Get-DedupStateDirectory $StateDirectory
    $key = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($directory.ToUpperInvariant())))
    $mutex = [Threading.Mutex]::new($false, "Global\DedupMasterConfig-$key")
    $acquired = $false
    try {
        try { $acquired = $mutex.WaitOne([TimeSpan]::FromSeconds(5)) }
        catch [Threading.AbandonedMutexException] { $acquired = $true }
        if (!$acquired) { throw 'Configuration is busy. Retry the update.' }
        $saved = Get-DedupConfig -StateDirectory $directory
        foreach ($name in $Changes.Keys) {
            if (!$saved.Contains($name)) { throw "Unsupported configuration setting: $name" }
            $saved[$name] = $Changes[$name]
        }
        Write-DedupJsonAtomic -Path ([IO.Path]::Combine($directory, 'config.json')) -Value $saved
        return $saved
    } finally {
        if ($acquired) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Confirm-DedupExecution {
    param([switch]$Live, [string]$ExecutionToken, [Parameter(Mandatory)][string]$RequiredToken)
    if (!$Live -or $WhatIfPreference) { return $false }
    if (![string]::Equals($ExecutionToken, $RequiredToken, [StringComparison]::Ordinal)) {
        throw "SAFETY_ABORT: Live execution requires the exact token $RequiredToken."
    }
    return $true
}
