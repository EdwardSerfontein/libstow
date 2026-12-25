# Installs a built Libstow into %LOCALAPPDATA%\Programs\Libstow and adds
# Desktop and Start menu shortcuts.
#   powershell -ExecutionPolicy Bypass -File scripts\install-windows.ps1 [-Source <folder>]
param(
    [string]$Source = (Join-Path $PSScriptRoot '..\build\windows\x64\runner\Release')
)
$ErrorActionPreference = 'Stop'

$Source = (Resolve-Path $Source).Path
if (-not (Test-Path (Join-Path $Source 'libstow.exe'))) {
    throw "libstow.exe not found in $Source. Build first: flutter build windows --release"
}

$dest = Join-Path $env:LOCALAPPDATA 'Programs\Libstow'
$exe = Join-Path $dest 'libstow.exe'

$running = Get-Process libstow -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -eq $exe }
if ($running) {
    throw 'Libstow is running from the install folder. Close it and run this again.'
}

New-Item -ItemType Directory -Force $dest | Out-Null
Copy-Item (Join-Path $Source '*') $dest -Recurse -Force
Write-Host "Installed to $dest"

$shell = New-Object -ComObject WScript.Shell
$places = @(
    [Environment]::GetFolderPath('Desktop'),
    (Join-Path ([Environment]::GetFolderPath('Programs')) '')
)
foreach ($dir in $places) {
    $lnk = $shell.CreateShortcut((Join-Path $dir 'Libstow.lnk'))
    $lnk.TargetPath = $exe
    $lnk.WorkingDirectory = $dest
    $lnk.IconLocation = "$exe,0"
    $lnk.Description = 'Libstow offline library'
    $lnk.Save()
    Write-Host "Shortcut: $(Join-Path $dir 'Libstow.lnk')"
}

# Open .zim files with Libstow (Explorer double-click and "Open with").
# Only this user's settings change; another program already chosen for .zim keeps it.
$classes = 'HKCU:\Software\Classes'
function Set-Key([string]$path, [string]$value) {
    if (-not (Test-Path $path)) { New-Item -Path $path -Force | Out-Null }
    Set-ItemProperty -Path $path -Name '(default)' -Value $value
}
Set-Key "$classes\Libstow.zim" 'ZIM book'
Set-Key "$classes\Libstow.zim\DefaultIcon" "`"$exe`",0"
Set-Key "$classes\Libstow.zim\shell\open\command" "`"$exe`" `"%1`""
$ext = "$classes\.zim"
if (-not (Test-Path $ext)) { New-Item -Path $ext -Force | Out-Null }
if (-not (Test-Path "$ext\OpenWithProgids")) { New-Item -Path "$ext\OpenWithProgids" -Force | Out-Null }
New-ItemProperty -Path "$ext\OpenWithProgids" -Name 'Libstow.zim' -Value '' -PropertyType String -Force | Out-Null
# What .zim opens with now, for this user or for every user (HKEY_CLASSES_ROOT shows both).
$current = (Get-ItemProperty -Path 'Registry::HKEY_CLASSES_ROOT\.zim' -Name '(default)' -ErrorAction SilentlyContinue).'(default)'
if (-not $current -or $current -eq 'Libstow.zim') {
    Set-ItemProperty -Path $ext -Name '(default)' -Value 'Libstow.zim'
    Write-Host '.zim files now open with Libstow'
} else {
    Write-Host ".zim files keep opening with $current; Libstow is in Open with"
}

Write-Host 'Done. Open Libstow from the Desktop or the Start menu.'
