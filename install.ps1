$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Repo       = 'deepucreator9-ai/TaskManager2'
$AssetName  = 'TaskManager2.zip'
$InstallDir = Join-Path $env:LOCALAPPDATA 'TaskManager2'
$ZipPath    = Join-Path $env:TEMP $AssetName
$Url        = "https://github.com/$Repo/releases/latest/download/$AssetName"

Write-Host "Downloading Task Manager 2.0..." -ForegroundColor Cyan
Invoke-WebRequest -Uri $Url -OutFile $ZipPath -UseBasicParsing

if (Test-Path $InstallDir) {
    Remove-Item $InstallDir -Recurse -Force
}
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
Expand-Archive -Path $ZipPath -DestinationPath $InstallDir -Force
Remove-Item $ZipPath -Force -ErrorAction SilentlyContinue

Get-ChildItem -Path $InstallDir -Recurse -File | Unblock-File -ErrorAction SilentlyContinue

Write-Host "Installed to $InstallDir" -ForegroundColor Green

$pwsh = Get-Command pwsh -ErrorAction SilentlyContinue
if (-not $pwsh) {
    Write-Host "`nPowerShell 7 (pwsh) is required to run Task Manager 2.0." -ForegroundColor Yellow
    Write-Host "Install it with: winget install Microsoft.PowerShell"
    Write-Host "Then run: pwsh -File `"$InstallDir\TaskManager2.ps1`""
    return
}

Write-Host "Launching Task Manager 2.0..." -ForegroundColor Cyan
& $pwsh.Source -NoProfile -ExecutionPolicy Bypass -File (Join-Path $InstallDir 'TaskManager2.ps1')