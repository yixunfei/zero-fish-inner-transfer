[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-WindowsX64Image([string]$file) {
    $stream = [IO.File]::OpenRead($file)
    $reader = [IO.BinaryReader]::new($stream)
    $invalid = "Expected an x64 Windows PE image: $file"
    try {
        # The DOS header points to the PE signature and COFF header.
        if ($stream.Length -lt 64 -or $reader.ReadUInt16() -ne 0x5a4d) {
            throw $invalid
        }
        $stream.Position = 0x3c
        $pe = [long]$reader.ReadUInt32()
        if ($pe -lt 64 -or $pe -gt ($stream.Length - 26)) {
            throw $invalid
        }
        $stream.Position = $pe
        if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne 0x8664) {
            throw $invalid
        }
        $stream.Position = $pe + 20
        $optionalSize = $reader.ReadUInt16()
        $flags = $reader.ReadUInt16()
        $dll = [IO.Path]::GetExtension($file) -ieq '.dll'
        if ($optionalSize -lt 2 -or $optionalSize -gt ($stream.Length - $stream.Position) -or
            ($flags -band 0x0002) -eq 0 -or [bool]($flags -band 0x2000) -ne $dll -or
            $reader.ReadUInt16() -ne 0x020b) {
            throw $invalid
        }
    } finally {
        $reader.Dispose()
    }
}

function Assert-NativeAssets($entries, [string]$manifest) {
    try {
        $native = (Get-Content -LiteralPath $entries[$manifest] -Raw -Encoding UTF8 |
            ConvertFrom-Json).'native-assets'.windows_x64
    } catch {
        throw "Cannot read Windows x64 native assets from the Flutter manifest: $manifest"
    }
    $receiveAsset = 'package:zero_fish_inner_transfer/core/windows_receive_io.dart'
    $required = if ($null -ne $native) { $native.PSObject.Properties[$receiveAsset] }
    $receiveLocation = @(if ($null -ne $required) { $required.Value })
    if ($receiveLocation.Count -ne 2 -or $receiveLocation[0] -cne 'absolute') {
        throw "Required bundled native asset is missing from the Flutter manifest: $receiveAsset"
    }
    foreach ($asset in $native.PSObject.Properties) {
        $location = @($asset.Value)
        if ($location.Count -eq 0 -or $location[0] -cne 'absolute') { continue }
        if ($location.Count -ne 2 -or $location[1] -isnot [string]) {
            throw "Invalid bundled native asset location: $($asset.Name)"
        }
        $file = [Uri]::UnescapeDataString($location[1])
        if ($file -match '[\\/:]' -or [IO.Path]::GetExtension($file) -ine '.dll' -or
            !$entries.ContainsKey($file)) {
            throw "Bundled native asset is missing from the install manifest or has an invalid path: $file"
        }
    }
}

$build = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../build'))
$platform = Join-Path $build 'windows/x64'
$release = [IO.Path]::GetFullPath((Join-Path $platform 'runner/Release'))
$manifest = Join-Path $platform 'install_manifest.txt'
if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) {
    throw 'Run flutter build windows --release before packaging.'
}

$paths = @(Join-Path $release 'zero_fish_inner_transfer.exe')
$paths += @(Get-Content -LiteralPath $manifest -Encoding UTF8 | Where-Object { $_ })
$releasePrefix = $release + [IO.Path]::DirectorySeparatorChar
$entries = @{}
foreach ($path in $paths) {
    $file = [IO.Path]::GetFullPath($path)
    if (-not $file.StartsWith($releasePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "The install manifest contains a file outside the x64 Release build. Rebuild with flutter build windows --release. File: $file"
    }
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        throw "Release file missing. Rebuild with flutter build windows --release. File: $file"
    }
    $entry = $file.Substring($releasePrefix.Length).Replace('\', '/')
    $entries[$entry] = $file
}

$nativeManifest = 'data/flutter_assets/NativeAssetsManifest.json'
foreach ($entry in @(
    'flutter_windows.dll',
    'flutter_secure_storage_windows_plugin.dll',
    'data/app.so',
    'data/icudtl.dat',
    'data/flutter_assets/AssetManifest.bin',
    $nativeManifest
)) {
    if (-not $entries.ContainsKey($entry)) {
        throw "Required Release entry is missing from the install manifest: $entry"
    }
}

foreach ($runtime in @('msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll')) {
    if (-not $entries.ContainsKey($runtime)) {
        throw "Required x64 Visual C++ runtime is missing from the install manifest: $runtime. Install the Visual Studio C++ desktop development workload with its redistributable files, then rebuild Windows Release."
    }
}

Assert-NativeAssets $entries $nativeManifest
foreach ($entry in $entries.Keys) {
    if ([IO.Path]::GetExtension($entry) -in @('.exe', '.dll')) {
        Assert-WindowsX64Image $entries[$entry]
    }
}

Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$dist = Join-Path $build 'dist'
[IO.Directory]::CreateDirectory($dist) | Out-Null
$archive = Join-Path $dist 'zero-fish-inner-transfer-windows-x64.zip'
$temporary = Join-Path $dist ('.zero-fish-inner-transfer-' + [Guid]::NewGuid().ToString('N') + '.zip')

try {
    $zip = [IO.Compression.ZipFile]::Open($temporary, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($entry in ($entries.Keys | Sort-Object)) {
            [IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $zip, $entries[$entry], $entry, [IO.Compression.CompressionLevel]::Optimal
            ) | Out-Null
        }
    } finally {
        $zip.Dispose()
    }

    if ([IO.File]::Exists($archive)) {
        [IO.File]::Replace($temporary, $archive, [NullString]::Value)
    } else {
        [IO.File]::Move($temporary, $archive)
    }
} finally {
    [IO.File]::Delete($temporary)
}

Get-Item -LiteralPath $archive
