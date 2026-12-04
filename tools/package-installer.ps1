[CmdletBinding()]
param([string]$MakeNsis = 'makensis.exe')

$ErrorActionPreference = 'Stop'
$compiler = (Get-Command $MakeNsis -CommandType Application).Source
$dist = Join-Path $PSScriptRoot '../build/dist'
$zip = Get-Item (Join-Path $dist 'zero-fish-inner-transfer-windows-x64.zip')
$stage = Join-Path ([IO.Path]::GetTempPath()) ('zero-fish-package-' + [guid]::NewGuid())
try {
    Expand-Archive -LiteralPath $zip.FullName -DestinationPath "$stage/payload"
    $root = (Resolve-Path "$stage/payload").Path
    $items = Get-ChildItem $root -Recurse -Force | Sort-Object { $_.FullName.Length } -Descending
    $commands = foreach ($item in $items) {
        $relative = $item.FullName.Substring($root.Length + 1).Replace('$','$$')
        $command = if ($item.PSIsContainer) { 'RMDir' } else { 'Delete' }
        '{0} "$INSTDIR\{1}"' -f $command,$relative
    }
    [IO.File]::WriteAllLines("$stage/remove.nsh", [string[]]$commands, [Text.UTF8Encoding]::new($true))
    $exe = Join-Path $root 'zero_fish_inner_transfer.exe'
    $info = (Get-Item $exe).VersionInfo
    $version = $info.ProductVersion
    $numeric = "$($info.FileMajorPart).$($info.FileMinorPart).$($info.FileBuildPart).$($info.FilePrivatePart)"
    & $compiler /V2 "/DStage=$stage" "/DVersion=$version" "/DNumeric=$numeric" "$PSScriptRoot/windows-installer.nsi"
    if ($LASTEXITCODE -ne 0) { throw "NSIS failed with exit code $LASTEXITCODE" }
    $target = Join-Path $dist 'zero-fish-inner-transfer-windows-x64-setup.exe'
    Copy-Item -LiteralPath "$stage/zero-fish-installer.exe" -Destination $target -Force
    Get-Item $target
} finally {
    $path = [IO.Path]::GetFullPath($stage)
    if ((Test-Path -LiteralPath $path) -and [IO.Path]::GetDirectoryName($path) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and [IO.Path]::GetFileName($path) -match '^zero-fish-package-[0-9a-f-]{36}$') {
        Remove-Item -LiteralPath $path -Recurse -Force
    }
}
