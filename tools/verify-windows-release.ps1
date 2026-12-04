[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$ScratchDirectory = [IO.Path]::GetTempPath(),
    [switch]$ExistingProfile
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (![Environment]::Is64BitProcess -or [Environment]::OSVersion.Platform -ne 'Win32NT') {
    throw 'Run this check in 64-bit PowerShell on Windows.'
}

$runtimeNames = @('msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll')
$moduleNames = @('flutter_windows.dll', 'flutter_secure_storage_windows_plugin.dll') + $runtimeNames
$archive = Get-Item -LiteralPath $Package
if ($archive.PSIsContainer -or $archive.Extension -ine '.zip') {
    throw 'Package must be a Windows Release ZIP file.'
}
$profile = Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'io.zeroinnerchat/zero_inner_chat'
$identityFile = Join-Path $profile 'flutter_secure_storage.dat'

function Get-InstalledRuntime {
    foreach ($view in @([Microsoft.Win32.RegistryView]::Registry64, [Microsoft.Win32.RegistryView]::Registry32)) {
        $registry = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
        try {
            $key = $registry.OpenSubKey('SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64')
            if ($null -eq $key) { continue }
            try {
                $installed = $key.GetValue('Installed')
                $version = $key.GetValue('Version')
                if ($installed -eq 1 -or ($null -eq $installed -and $version)) {
                    $true
                    return
                }
            } finally {
                $key.Dispose()
            }
        } finally {
            $registry.Dispose()
        }
    }
    $false
}

function Get-ProfileHashes {
    if (Test-Path -LiteralPath $profile -PathType Container) {
        Get-ChildItem -LiteralPath $profile -File -Force -Recurse | Sort-Object FullName | ForEach-Object {
            "$($_.FullName.Substring($profile.Length)) $((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash)"
        }
    }
}

function Assert-ProfileCanStartUnchanged {
    foreach ($entry in @($identityFile, (Join-Path $profile 'session.lock'))) {
        if (!(Test-Path -LiteralPath $entry -PathType Leaf)) {
            throw 'Existing-profile mode needs an initialized profile.'
        }
    }
    # Startup removes expired history and recovers recorded temporary files.
    $cutoff = [DateTime]::UtcNow.AddDays(-7).AddMinutes(1)
    foreach ($folder in @('receive-partials', 'receipts', 'sent')) {
        $path = Join-Path $profile $folder
        if (!(Test-Path -LiteralPath $path -PathType Container)) { continue }
        foreach ($file in (Get-ChildItem -LiteralPath $path -File -Force)) {
            if ($folder -eq 'receive-partials' -or $file.Extension -eq '.part' -or $file.LastWriteTimeUtc -lt $cutoff) {
                throw 'Existing profile has a file that startup may clean up. Use a fresh test account.'
            }
            if ($folder -eq 'sent' -and $file.Extension -eq '.json') {
                $record = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
                if (([DateTimeOffset]$record.createdAt).UtcDateTime -lt $cutoff) {
                    throw 'Existing profile has expired send history. Use a fresh test account.'
                }
            }
        }
    }
}

function Wait-Listener([Diagnostics.Process]$process, [Diagnostics.Stopwatch]$clock) {
    while ($clock.Elapsed.TotalSeconds -lt 30) {
        $process.Refresh()
        if ($process.HasExited) { throw "Packaged process exited with code $($process.ExitCode)." }
        $listener = Get-NetTCPConnection -OwningProcess $process.Id -State Listen -ErrorAction SilentlyContinue |
            Where-Object { $_.LocalAddress -in @('0.0.0.0', '127.0.0.1') } | Select-Object -First 1
        if ($listener) { return $listener }
        Start-Sleep -Milliseconds 150
    }
    throw 'Packaged process did not open its IPv4 receive listener within 30 seconds.'
}

function Assert-AppLocalModules([Diagnostics.Process]$process, [string]$directory) {
    $process.Refresh()
    foreach ($name in $moduleNames) {
        $loaded = $process.Modules | Where-Object ModuleName -eq $name | Select-Object -First 1
        if (!$loaded -or $loaded.FileName -ine (Join-Path $directory $name)) {
            throw "The application did not load $name from the extracted package."
        }
    }
}

$systemRuntime = @($runtimeNames | Where-Object {
    Test-Path -LiteralPath (Join-Path ([Environment]::SystemDirectory) $_) -PathType Leaf
})
$runtimeInstalled = Get-InstalledRuntime
if (Get-Process -Name 'zero_fish_inner_transfer' -ErrorAction SilentlyContinue) {
    throw 'Close the running Zero app before checking the package.'
}
if ($ExistingProfile) {
    Assert-ProfileCanStartUnchanged
} else {
    if ($runtimeInstalled -or $systemRuntime.Count -gt 0) {
        throw 'Clean-host check requires Windows without the x64 Visual C++ runtime.'
    }
    if (Test-Path -LiteralPath $profile) {
        throw 'Clean-host check requires a Windows account that has not started Zero before.'
    }
}
$before = @(Get-ProfileHashes)

$scratch = Get-Item -LiteralPath $ScratchDirectory
if (!$scratch.PSIsContainer) { throw 'ScratchDirectory must be an existing folder.' }
$work = (New-Item -ItemType Directory -Path (Join-Path $scratch.FullName ('zero-release-check-' + [Guid]::NewGuid().ToString('N')))).FullName
$unpacked = Join-Path $work 'Extracted Package'
$cwd = (New-Item -ItemType Directory -Path (Join-Path $work 'Start Directory')).FullName
$process = $null
try {
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($archive.FullName, $unpacked)
    $archiveHash = (Get-FileHash -LiteralPath $archive.FullName -Algorithm SHA256).Hash
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $process = Start-Process -FilePath (Join-Path $unpacked 'zero_fish_inner_transfer.exe') -WorkingDirectory $cwd -WindowStyle Hidden -PassThru
    $listener = Wait-Listener $process $clock
    $clock.Stop()
    Assert-AppLocalModules $process $unpacked
    if (!(Test-Path -LiteralPath $identityFile -PathType Leaf) -or (Get-Item -LiteralPath $identityFile).Length -eq 0) {
        throw 'The application did not initialize its device identity.'
    }
    $report = [ordered]@{
        mode = if ($ExistingProfile) { 'existing-profile' } else { 'clean-host' }
        windowsVersion = [Environment]::OSVersion.Version.ToString()
        packageSha256 = $archiveHash
        vcX64Registered = $runtimeInstalled
        vcModulesInSystemDirectory = @($systemRuntime)
        vcModulesLoadedFromPackage = $runtimeNames.Count
        identityCreated = !$ExistingProfile
        listenerPort = $listener.LocalPort
        listenerObservedMs = $clock.ElapsedMilliseconds
    }
} finally {
    if ($null -ne $process) {
        $process.Refresh()
        if (!$process.HasExited -and (!$process.CloseMainWindow() -or !$process.WaitForExit(5000))) {
            Stop-Process -InputObject $process
            if (!$process.WaitForExit(5000)) { throw 'The test process is still running.' }
        }
    }
    $resolved = (Resolve-Path -LiteralPath $work).ProviderPath
    $scratchPrefix = $scratch.FullName.TrimEnd('\') + '\'
    if ($resolved -ine $work -or !$resolved.StartsWith($scratchPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Unsafe temporary directory path.'
    }
    for ($item = Get-Item -LiteralPath $resolved -Force; $null -ne $item; $item = $item.Parent) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Temporary directory path contains a reparse point.'
        }
    }
    foreach ($file in (Get-ChildItem -LiteralPath $resolved -Force -Recurse)) {
        if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Temporary directory contains a reparse point.'
        }
    }
    Remove-Item -LiteralPath $resolved -Recurse -Force
    if ($ExistingProfile) {
        $after = @(Get-ProfileHashes)
        if (!$after.Count -or (Compare-Object $before $after)) { throw 'Existing profile changed during the check.' }
    }
}
if ($ExistingProfile) {
    $report['existingProfileUnchanged'] = $true
}
$report | ConvertTo-Json -Compress
