# Lofi Radio - one-time setup: downloads portable mpv + yt-dlp into .\bin
$ErrorActionPreference = 'Stop'
$AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Bin = Join-Path $AppDir 'bin'
$Tmp = Join-Path $env:TEMP 'LofiRadioSetup'
New-Item -ItemType Directory -Force -Path $Bin, $Tmp | Out-Null
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ProgressPreference = 'SilentlyContinue'
$Host.UI.RawUI.WindowTitle = 'Lofi Radio setup'

function Get-File($url, $out) {
    Write-Host "  downloading $url"
    Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $out -Headers @{ 'User-Agent' = 'LofiRadio' }
}

$ok = $true
Write-Host ''
Write-Host 'Lofi Radio: installing mpv and yt-dlp (one time, ~40 MB)...' -ForegroundColor Cyan

# --- yt-dlp ---
try {
    if (-not (Test-Path (Join-Path $Bin 'yt-dlp.exe'))) {
        Write-Host 'yt-dlp:'
        Get-File 'https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe' (Join-Path $Bin 'yt-dlp.exe')
    }
    Write-Host 'yt-dlp: OK' -ForegroundColor Green
} catch { $ok = $false; Write-Host "yt-dlp FAILED: $_" -ForegroundColor Red }

# --- mpv (portable shinchiro build, extracted with standalone 7zr.exe) ---
try {
    if (-not (Test-Path (Join-Path $Bin 'mpv.exe'))) {
        Write-Host 'mpv:'
        $rel = Invoke-RestMethod -UseBasicParsing -Uri 'https://api.github.com/repos/shinchiro/mpv-winbuild-cmake/releases/latest' -Headers @{ 'User-Agent' = 'LofiRadio' }
        $asset = $rel.assets | Where-Object { $_.name -match '^mpv-x86_64-\d{8}-git-[0-9a-f]+\.7z$' } | Select-Object -First 1
        if (-not $asset) { throw 'mpv build not found in the latest release.' }
        $arch = Join-Path $Tmp $asset.name
        Get-File $asset.browser_download_url $arch
        $sevenZip = Join-Path $Tmp '7zr.exe'
        Get-File 'https://www.7-zip.org/a/7zr.exe' $sevenZip
        Write-Host '  extracting...'
        & $sevenZip x $arch "-o$Bin" -y | Out-Null
        if (-not (Test-Path (Join-Path $Bin 'mpv.exe'))) { throw 'extraction failed.' }
    }
    Write-Host 'mpv: OK' -ForegroundColor Green
} catch {
    Write-Host "mpv portable download failed: $_" -ForegroundColor Yellow
    Write-Host 'Trying winget...'
    try {
        winget install -e --id shinchiro.mpv --accept-source-agreements --accept-package-agreements
    } catch {}
    $p = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = $p
    if (-not (Get-Command mpv.exe -ErrorAction SilentlyContinue)) { $ok = $false; Write-Host 'mpv FAILED.' -ForegroundColor Red }
}

Remove-Item $Tmp -Recurse -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($ok) {
    Write-Host 'Done. Lofi Radio will start now.' -ForegroundColor Green
    Start-Sleep -Seconds 2
} else {
    Write-Host 'Setup did not finish. Check your internet / VPN and run Lofi Radio again.' -ForegroundColor Red
    Write-Host 'Press Enter to close.'
    [void](Read-Host)
    exit 1
}
