#Requires -Version 5.1
<#
.SYNOPSIS
Installs LemonVox for the current user (no administrator rights).

.DESCRIPTION
Copies LemonVox and its bundled Lemonade to %LOCALAPPDATA%\Programs\LemonVox, adds a Start menu
shortcut and an Apps & features entry for this user. Running it again updates an
existing install in place; settings in HKCU\Software\LemonVox are preserved.

.PARAMETER StartAtSignIn
Also start LemonVox when you sign in to Windows.
#>
param([switch]$StartAtSignIn, [switch]$NoLaunch)
$ErrorActionPreference = 'Stop'

$source = $PSScriptRoot
$exe = Join-Path $source 'LemonVox.exe'
$lemonadeSource = Join-Path $source 'Lemonade'
if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'LemonVox.exe not found next to install.ps1' }
foreach ($name in 'lemond.exe', 'LICENSE', 'resources\defaults.json', 'resources\server_models.json', 'resources\backend_versions.json') {
    if (-not (Test-Path -LiteralPath (Join-Path $lemonadeSource $name) -PathType Leaf)) {
        throw "Built-in Lemonade is missing $name. Extract the full ZIP before installing."
    }
}
$version = (Get-Content (Join-Path $source 'VERSION.txt') -TotalCount 1).Trim()

$target = Join-Path $env:LOCALAPPDATA 'Programs\LemonVox'
$startMenu = Join-Path ([Environment]::GetFolderPath('Programs')) 'LemonVox.lnk'
$startup = Join-Path ([Environment]::GetFolderPath('Startup')) 'LemonVox.lnk'
$uninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\LemonVox'

# An update must not replace a running executable.
$installedExe = Join-Path $target 'LemonVox.exe'
Get-Process -Name LemonVox -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -and ([IO.Path]::GetFullPath($_.Path) -eq [IO.Path]::GetFullPath($installedExe)) } |
    ForEach-Object {
        Stop-Process -Id $_.Id
        if (-not $_.WaitForExit(5000)) { throw 'LemonVox is still running. Close it and retry.' }
    }

# Windows closes LemonVox's process job on exit. Wait for that exact child.
$lemonadeExe = Join-Path $target 'Lemonade\lemond.exe'
Get-Process -Name lemond -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -eq $lemonadeExe } |
    ForEach-Object {
        if (-not $_.WaitForExit(5000)) { throw 'Built-in Lemonade is still running. Retry after it exits.' }
    }

New-Item -ItemType Directory -Force $target | Out-Null
$lemonadeTarget = Join-Path $target 'Lemonade'
$suffix = [Guid]::NewGuid().ToString('N')
$staged = Join-Path $target "Lemonade-staged-$suffix"
$previous = Join-Path $target "Lemonade-previous-$suffix"
try {
    Copy-Item -LiteralPath $lemonadeSource -Destination $staged -Recurse
    if (Test-Path -LiteralPath $lemonadeTarget) {
        Move-Item -LiteralPath $lemonadeTarget -Destination $previous
    }
    try {
        Move-Item -LiteralPath $staged -Destination $lemonadeTarget
    } catch {
        if (Test-Path -LiteralPath $previous) {
            Move-Item -LiteralPath $previous -Destination $lemonadeTarget
        }
        throw
    }
    if (Test-Path -LiteralPath $previous) { Remove-Item -LiteralPath $previous -Recurse -Force }
} finally {
    if (Test-Path -LiteralPath $staged) { Remove-Item -LiteralPath $staged -Recurse -Force }
}
foreach ($name in 'LemonVox.exe', 'uninstall.ps1', 'README.txt', 'LICENSE.txt', 'THIRD_PARTY_NOTICES.txt', 'VERSION.txt') {
    $file = Join-Path $source $name
    if (Test-Path $file) { Copy-Item $file $target -Force }
}

$shell = New-Object -ComObject WScript.Shell
function New-Shortcut([string]$path) {
    $link = $shell.CreateShortcut($path)
    $link.TargetPath = $installedExe
    $link.WorkingDirectory = $target
    $link.Description = 'LemonVox dictation'
    $link.Save()
}
New-Shortcut $startMenu
if ($StartAtSignIn) { New-Shortcut $startup } elseif (Test-Path $startup) { Remove-Item $startup }

$size = [int]((Get-ChildItem -LiteralPath $target -File -Recurse | Measure-Object Length -Sum).Sum / 1KB)
New-Item -Force $uninstallKey | Out-Null
$uninstall = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$target\uninstall.ps1`""
$values = @{
    DisplayName = 'LemonVox'; DisplayVersion = $version; Publisher = 'LemonVox'
    DisplayIcon = "$installedExe,0"; InstallLocation = $target; UninstallString = $uninstall
    QuietUninstallString = "$uninstall -Quiet"; NoModify = 1; NoRepair = 1; EstimatedSize = $size
}
foreach ($entry in $values.GetEnumerator()) {
    $type = if ($entry.Value -is [int]) { 'DWord' } else { 'String' }
    New-ItemProperty -Path $uninstallKey -Name $entry.Key -Value $entry.Value -PropertyType $type -Force | Out-Null
}

Write-Host "LemonVox $version installed to $target"
Write-Host 'Built-in Lemonade is included. Open LemonVox Settings to choose a server and set up models.'
if (-not $NoLaunch) { Start-Process $installedExe }
