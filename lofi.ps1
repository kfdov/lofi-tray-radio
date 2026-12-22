# Lofi Radio - tray player for the Lofi Girl YouTube live stream (audio only)
# Runs from whatever folder it is in; creates a Start menu shortcut (start with Windows is opt-in).
# -Startup: launched by Windows at sign-in -> sits in the tray, paused, no network use.
# Tray icon: left click = control panel, right click = menu.
# Hotkeys: Media Play/Pause or Ctrl+Alt+P = play/pause, Ctrl+Alt+Up/Down = stream volume,
#          Ctrl+Alt+S = what's playing.

param([switch]$Startup)
$script:ScriptTime = (Get-Item $PSCommandPath).LastWriteTime
$script:LastReloadCheck = Get-Date
$ErrorActionPreference = 'Stop'
$AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DataDir = $AppDir
$Bin = Join-Path $DataDir 'bin'
$LogFile = Join-Path $AppDir 'log.txt'
$SettingsFile = Join-Path $AppDir 'settings.json'
$TmpDir = Join-Path $env:TEMP 'LofiRadio'
$PipeName = 'lofiradio'
New-Item -ItemType Directory -Force -Path $TmpDir, $Bin | Out-Null
if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 512KB) { Remove-Item $LogFile -Force }

function Log([string]$msg) {
    try { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $msg" | Out-File -FilePath $LogFile -Append -Encoding utf8 } catch {}
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)
[System.Windows.Forms.Application]::add_ThreadException({ param($s, $e) Log "UI error: $($e.Exception.Message)" })

# ---------- single instance ----------
$PlayEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, 'Local\LofiRadioPlay')
$createdNew = $false
$Mutex = New-Object System.Threading.Mutex($true, 'Local\LofiRadioTray', [ref]$createdNew)
if (-not $createdNew) {
    # this same script already running, but started before the file was updated?
    # stop it so this up-to-date one takes over
    $old = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -and
                $_.CommandLine.Contains($PSCommandPath) -and $_.CreationDate -lt $script:ScriptTime })
    if ($old.Count -gt 0) {
        $old | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        try { $createdNew = $Mutex.WaitOne(5000) } catch [System.Threading.AbandonedMutexException] { $createdNew = $true }
    }
}
if (-not $createdNew) {
    # already running: a manual launch means "play"
    if (-not $Startup) { [void]$PlayEvent.Set() }
    exit
}

Log "--- Lofi Radio starting $(if ($Startup) { '(startup)' }) ---"

# ---------- settings ----------
$Settings = @{
    VideoId   = ''
    Station   = ''
    Volume    = 70
    AutoSong  = $false
    MediaKey  = $true
    RunAtStartup = $false
    InstallTip = $true
}
if (Test-Path $SettingsFile) {
    try {
        $j = Get-Content $SettingsFile -Raw | ConvertFrom-Json
        foreach ($p in $j.PSObject.Properties) { $Settings[$p.Name] = $p.Value }
    } catch { Log "settings read failed: $_" }
}
function Save-Settings {
    try { $Settings | ConvertTo-Json | Set-Content -Path $SettingsFile -Encoding utf8 } catch { Log "settings save failed: $_" }
}

# ---------- find mpv / yt-dlp ----------
function Find-Exe([string]$name) {
    $c = Join-Path $Bin "$name.exe"
    if (Test-Path $c) { return $c }
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
    foreach ($c in @(
            (Join-Path $env:USERPROFILE "mpv\$name.exe"),
            (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links\$name.exe"),
            (Join-Path $env:ProgramFiles "mpv\$name.exe"))) {
        if ($c -and (Test-Path $c)) { return $c }
    }
    $cmd = Get-Command "$name.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    return $null
}

$MpvExe = Find-Exe 'mpv'
$YtdlpExe = Find-Exe 'yt-dlp'
if (-not $MpvExe -or -not $YtdlpExe) {
    Log 'mpv or yt-dlp missing, running setup'
    $setup = Join-Path $AppDir 'setup.ps1'
    $p = Start-Process powershell.exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$setup`"") -PassThru -Wait
    $MpvExe = Find-Exe 'mpv'
    $YtdlpExe = Find-Exe 'yt-dlp'
}
if (-not $MpvExe -or -not $YtdlpExe) {
    Log 'mpv or yt-dlp still missing, exiting'
    [System.Windows.Forms.MessageBox]::Show("Couldn't install mpv / yt-dlp.`nCheck your internet or VPN and start Lofi Radio again.", 'Lofi Radio') | Out-Null
    exit
}
Log "mpv: $MpvExe"
Log "yt-dlp: $YtdlpExe"

# kill a radio mpv left over from a previous crash
try {
    Get-CimInstance Win32_Process -Filter "Name='mpv.exe'" |
        Where-Object { $_.CommandLine -like "*pipe\$PipeName*" } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
} catch {}

function Quote-Arg([string]$a) { if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a } }

# ---------- radio process ----------
$script:Mpv = $null
$script:MpvStarted = $null
$script:WantPlaying = $false
$script:FailCount = 0
$script:RestartAt = $null

# Playback: yt-dlp gives us the direct HLS address of the audio track, and mpv plays that
# address itself (no ytdl wrapper). Played this way, mpv joins the stream at the LIVE point;
# through mpv's ytdl wrapper it started at the beginning of YouTube's 1-hour replay window.
$script:AudioUrl = $null
$script:AudioUrlFor = $null
$script:AudioUrlTime = Get-Date '2000-01-01'
$script:ResolveJob = $null
$ResolveScript = @'
param($YtdlpExe, $Url)
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $YtdlpExe
$psi.Arguments = "-g --no-warnings --no-playlist -f `"bestaudio/93/best`" `"$Url`""
$psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
$psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
$p = [System.Diagnostics.Process]::Start($psi)
$o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
if (-not $p.WaitForExit(90000)) { try { $p.Kill() } catch {}; return @{ Url = $null; Err = 'timeout' } }
$p.WaitForExit()
$u = $o.Result -split "`r?`n" | Where-Object { $_ -match '^https?://' } | Select-Object -First 1
@{ Url = $u; Err = $e.Result }
'@

function Start-Radio {
    Stop-Radio
    if (-not $script:CurrentUrl) { return }
    $fresh = $script:AudioUrl -and $script:AudioUrlFor -eq $script:CurrentUrl -and ((Get-Date) - $script:AudioUrlTime).TotalHours -lt 4
    if ($fresh) { Launch-Mpv; return }
    if ($script:ResolveJob) { return }
    $rs = [runspacefactory]::CreateRunspace(); $rs.Open()
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript($ResolveScript).AddArgument($YtdlpExe).AddArgument($script:CurrentUrl)
    $script:ResolveJob = @{ PS = $ps; RS = $rs; Handle = $ps.BeginInvoke(); For = $script:CurrentUrl; Started = Get-Date }
    Log 'resolving stream address'
}

function Check-ResolveJob {
    $j = $script:ResolveJob
    if (-not $j -or -not $j.Handle.IsCompleted) { return }
    $res = $null
    try { foreach ($o in $j.PS.EndInvoke($j.Handle)) { $b = $o.psobject.BaseObject; if ($b -is [hashtable]) { $res = $b } } } catch { Log "resolve failed: $_" }
    try { $j.PS.Dispose(); $j.RS.Dispose() } catch {}
    $script:ResolveJob = $null
    if ($res -and $res.Url) {
        $script:AudioUrl = $res.Url; $script:AudioUrlFor = $j.For; $script:AudioUrlTime = Get-Date
        $itag = if ($res.Url -match '/itag/(\d+)/') { $matches[1] } else { '?' }
        Log "stream address ok (format $itag)"
        if ($script:WantPlaying -and -not $script:Mpv) {
            if ($j.For -eq $script:CurrentUrl) { Launch-Mpv } else { Start-Radio }
        }
    } else {
        $err = if ($res) { ($res.Err -split "`n" | Where-Object { $_ -match 'ERROR' } | Select-Object -First 1) } else { '' }
        Log "couldn't get stream address: $err"
        if ($script:WantPlaying) { $script:FailCount++; $script:RestartAt = (Get-Date).AddSeconds([Math]::Min(60, 5 * $script:FailCount)) }
    }
}

# live.lua writes "<pid> paused" / "<pid> playing" here whenever the player's pause state changes,
# so a pause from headphones or the Windows media panel also reaches the tray icon.
$StateFile = Join-Path $TmpDir 'state.txt'
$script:LastState = ''
$script:MpvUrl = $null

function Test-MpvAlive { return [bool]($script:Mpv -and -not $script:Mpv.HasExited) }

function Sync-PlayerState {
    if (-not $script:Mpv) { return }
    $st = ''
    try { $st = [System.IO.File]::ReadAllText($StateFile).Trim() } catch { return }
    if ($st -eq $script:LastState -or $st -notmatch '^(\d+) (paused|playing)$') { return }
    $statePid = [int]$matches[1]; $playing = ($matches[2] -eq 'playing')
    $script:LastState = $st
    if ($statePid -ne $script:Mpv.Id -or $playing -eq $script:WantPlaying) { return }
    Log "$(if ($playing) { 'play' } else { 'paused' }) (media key / headphones / Windows panel)"
    $script:WantPlaying = $playing
    $script:RestartAt = $null
    Update-UiState
}

function Launch-Mpv {
    # hacks=no: without it mpv 'refreshes' an audio-only track by seeking, and that seek lands
    # on the first segment of YouTube's replay window, i.e. exactly one hour in the past
    $a = @('--no-config', '--no-video', '--force-window=no', '--idle=no', '--title=Lofi Radio', '--ytdl=no',
        "--input-ipc-server=\\.\pipe\$PipeName",
        '--demuxer-lavf-o=live_start_index=-3,extension_picky=0', '--demuxer-lavf-hacks=no', '--cache=yes',
        "--script=$(Join-Path $AppDir 'live.lua')", "--script-opts=live-state=$StateFile",
        "--volume=$($Settings.Volume)",
        "--log-file=$(Join-Path $DataDir 'mpv.log')",
        $script:AudioUrl)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $MpvExe
    $psi.Arguments = ($a | ForEach-Object { Quote-Arg $_ }) -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    try {
        $script:Mpv = [System.Diagnostics.Process]::Start($psi)
        $script:MpvStarted = Get-Date
        $script:MpvUrl = $script:AudioUrlFor
        Log "mpv started (pid $($script:Mpv.Id))"
    } catch { Log "mpv start failed: $_"; $script:Mpv = $null }
}

function Stop-Radio {
    if ($script:Mpv) {
        try { if (-not $script:Mpv.HasExited) { $script:Mpv.Kill() } } catch {}
        $script:Mpv = $null
    }
}

function Send-Mpv([object[]]$cmd) {
    if (-not (Test-MpvAlive)) { return $false }
    $pipe = $null
    try {
        $pipe = New-Object System.IO.Pipes.NamedPipeClientStream('.', $PipeName, [System.IO.Pipes.PipeDirection]::InOut)
        $pipe.Connect(300)
        $json = (@{ command = $cmd } | ConvertTo-Json -Compress) + "`n"
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
        $pipe.Write($bytes, 0, $bytes.Length)
        $pipe.Flush()
        return $true
    } catch { return $false }
    finally { if ($pipe) { $pipe.Dispose() } }
}

# ---------- "what's playing" (grab one frame + Windows OCR, in background) ----------
$SongScript = @'
param($MpvExe, $YtdlpExe, $Url, $OutDir, $CachedHls, $TraceFile)
$result = @{ Lines = @(); Frame = $null; Hls = $CachedHls; Error = $null; Log = @() }
function T([string]$m) { try { "$(Get-Date -Format 'HH:mm:ss')  $m" | Out-File -FilePath $TraceFile -Append -Encoding utf8 } catch {} }
T '--- song check ---'
function Run-Proc($exe, [string[]]$argv, [int]$timeoutMs) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = ($argv | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' '
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($timeoutMs)) { try { $p.Kill() } catch {}; return @{ Code = -1; Out = ''; Err = 'timeout' } }
    $p.WaitForExit()
    return @{ Code = $p.ExitCode; Out = $o.Result; Err = $e.Result }
}
try {
    $png = Join-Path $OutDir '00000001.png'
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        if (-not $result.Hls) {
            T 'yt-dlp -g ...'
            $r = Run-Proc $YtdlpExe @('-g', '--no-warnings', '-f', '95/best[height<=720]/best', $Url) 90000
            $u = $r.Out -split "`r?`n" | Where-Object { $_ -match '^https?://' } | Select-Object -Last 1
            if ($u) { $result.Hls = $u } else { $result.Log += "yt-dlp -g failed: $($r.Err)" }
        }
        $src = if ($result.Hls) { $result.Hls } else { $Url }
        Get-ChildItem $OutDir -Filter '0*.png' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
        $argv = @('--no-config', '--no-audio', '--frames=1', '--vo=image', '--vo-image-format=png',
            "--vo-image-outdir=$OutDir", "--script-opts=ytdl_hook-ytdl_path=$YtdlpExe",
            '--ytdl-format=95/best[height<=720]/best', $src)
        T "grabbing frame from: $($src.Substring(0, [Math]::Min(60, $src.Length)))..."
        $r = Run-Proc $MpvExe $argv 60000
        T "mpv exit $($r.Code), frame exists: $(Test-Path $png)"
        if (Test-Path $png) { break }
        $result.Log += "frame grab failed (attempt $attempt, exit $($r.Code))"
        $result.Hls = $null
    }
    if (-not (Test-Path $png)) { throw "couldn't grab a frame from the stream" }

    Add-Type -AssemblyName System.Drawing
    $frame = Join-Path $OutDir 'frame.png'
    Copy-Item $png $frame -Force
    $result.Frame = $frame

    # Prepare images for OCR. The song title sits in a small box in the top-left corner
    # (title on the first line, artist below), so crop that area, enlarge it 4x and
    # make an inverted grayscale copy (dark text on light background reads best).
    function Save-Region($src, [double]$x0, [double]$y0, [double]$x1, [double]$y1, [double]$scale, [bool]$invert, $out) {
        $sx = [int]($src.Width * $x0); $sy = [int]($src.Height * $y0)
        $sw = [int]($src.Width * ($x1 - $x0)); $sh = [int]($src.Height * ($y1 - $y0))
        $w = [int]([Math]::Min($sw * $scale, 2500)); $h = [int]($sh * ($w / $sw))
        $bmpOut = New-Object System.Drawing.Bitmap $w, $h
        $g = [System.Drawing.Graphics]::FromImage($bmpOut)
        $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $attr = New-Object System.Drawing.Imaging.ImageAttributes
        if ($invert) {
            $m = New-Object System.Drawing.Imaging.ColorMatrix
            $m.Matrix00 = -0.3; $m.Matrix01 = -0.3; $m.Matrix02 = -0.3
            $m.Matrix10 = -0.59; $m.Matrix11 = -0.59; $m.Matrix12 = -0.59
            $m.Matrix20 = -0.11; $m.Matrix21 = -0.11; $m.Matrix22 = -0.11
            $m.Matrix33 = 1; $m.Matrix40 = 1; $m.Matrix41 = 1; $m.Matrix42 = 1; $m.Matrix44 = 1
            $attr.SetColorMatrix($m)
        }
        $g.DrawImage($src, (New-Object System.Drawing.Rectangle(0, 0, $w, $h)), $sx, $sy, $sw, $sh, [System.Drawing.GraphicsUnit]::Pixel, $attr)
        $g.Dispose()
        $bmpOut.Save($out, [System.Drawing.Imaging.ImageFormat]::Png)
        $bmpOut.Dispose()
    }
    $img = [System.Drawing.Image]::FromFile($png)
    $cornerInv = Join-Path $OutDir 'ocr_corner_inv.png'
    $corner = Join-Path $OutDir 'ocr_corner.png'
    $full = Join-Path $OutDir 'ocr_full.png'
    Save-Region $img 0.062 0.035 0.45 0.10 4 $true $cornerInv
    Save-Region $img 0.062 0.035 0.45 0.10 4 $false $corner
    Save-Region $img 0 0 1 1 2 $false $full
    $img.Dispose()

    T 'running OCR'
    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    $null = [Windows.Storage.StorageFile,Windows.Storage,ContentType=WindowsRuntime]
    $null = [Windows.Media.Ocr.OcrEngine,Windows.Foundation,ContentType=WindowsRuntime]
    $null = [Windows.Graphics.Imaging.BitmapDecoder,Windows.Graphics,ContentType=WindowsRuntime]
    $null = [Windows.Globalization.Language,Windows.Globalization,ContentType=WindowsRuntime]
    $asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
            $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' })[0]
    function Await($op, [Type]$t) {
        $task = $asTaskGeneric.MakeGenericMethod($t).Invoke($null, @($op))
        $null = $task.Wait(-1)
        $task.Result
    }
    $lang = [Windows.Globalization.Language]::new('en-US')
    if ([Windows.Media.Ocr.OcrEngine]::IsLanguageSupported($lang)) { $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage($lang) }
    else { $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages() }
    if (-not $engine) { throw 'Windows OCR is not available' }
    function Ocr-File($path) {
        $file = Await ([Windows.Storage.StorageFile]::GetFileFromPathAsync($path)) ([Windows.Storage.StorageFile])
        $stream = Await ($file.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream])
        $decoder = Await ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
        $bmp = Await ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
        $ocr = Await ($engine.RecognizeAsync($bmp)) ([Windows.Media.Ocr.OcrResult])
        $stream.Dispose()
        @($ocr.Lines | ForEach-Object { $_.Text.Trim() } | Where-Object { $_.Length -ge 2 })
    }
    $lines = @(Ocr-File $cornerInv)
    T "corner (inverted): $($lines -join ' | ')"
    if ($lines.Count -eq 0) { $lines = @(Ocr-File $corner); T "corner: $($lines -join ' | ')" }
    if ($lines.Count -ge 2) { $lines = @("$($lines[0]) - $($lines[1])") }
    if ($lines.Count -eq 0) {
        $lines = @(Ocr-File $full | Where-Object { $_ -notmatch 'APPLE MUSIC|Link in the description|^LOFI$' -and $_.Length -ge 3 })
        T "full frame: $($lines -join ' | ')"
    }
    $result.Lines = $lines
    T "OCR lines: $($result.Lines -join ' | ')"
} catch { $result.Error = "$_"; T "ERROR: $_ (line $($_.InvocationInfo.ScriptLineNumber))" }
try { [pscustomobject]$result | ConvertTo-Json -Depth 4 | Set-Content -Path (Join-Path $OutDir 'result.json') -Encoding UTF8 } catch { T "result save failed: $_" }
$result
'@

$script:SongJob = $null
$script:HlsCache = $null
$script:HlsTime = Get-Date '2000-01-01'
$script:LastFrame = $null
$script:SongFirst = $null
$script:NextAutoSong = Get-Date

function Start-SongCheck([bool]$notify) {
    if ($script:SongJob) { return }
    if (-not $script:CurrentUrl) { Set-SongText 'Press Play first.'; return }
    Set-SongText "Checking what's playing..."
    if (((Get-Date) - $script:HlsTime).TotalHours -gt 3) { $script:HlsCache = $null }
    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    Remove-Item (Join-Path $TmpDir 'result.json') -Force -ErrorAction SilentlyContinue
    [void]$ps.AddScript($SongScript).AddArgument($MpvExe).AddArgument($YtdlpExe).AddArgument($script:CurrentUrl).AddArgument($TmpDir).AddArgument($script:HlsCache).AddArgument((Join-Path $AppDir 'song-debug.txt'))
    $script:SongJob = @{ PS = $ps; RS = $rs; Handle = $ps.BeginInvoke(); Notify = $notify; Started = Get-Date }
}

function Check-SongJob {
    $j = $script:SongJob
    if (-not $j) { return }
    if (-not $j.Handle.IsCompleted) {
        if (((Get-Date) - $j.Started).TotalSeconds -gt 180) {
            try { $j.PS.Stop() } catch {}
            $j.PS.Dispose(); $j.RS.Dispose(); $script:SongJob = $null
            Set-SongText "Timed out while checking the song."
        }
        return
    }
    $res = $null
    try {
        foreach ($o in $j.PS.EndInvoke($j.Handle)) {
            $b = $o.psobject.BaseObject
            if ($b -is [hashtable] -and $b.ContainsKey('Lines')) { $res = $b }
        }
        foreach ($err in $j.PS.Streams.Error) { Log "song script: $err" }
    } catch { $res = @{ Lines = @(); Error = "$_"; Log = @() } }
    if (-not $res) {
        $rf = Join-Path $TmpDir 'result.json'
        if (Test-Path $rf) { try { $res = Get-Content $rf -Raw | ConvertFrom-Json } catch { Log "result.json read failed: $_" } }
        Log "song job state: $($j.PS.InvocationStateInfo.State) $($j.PS.InvocationStateInfo.Reason)"
    }
    try { $j.PS.Dispose(); $j.RS.Dispose() } catch {}
    $script:SongJob = $null
    if (-not $res) { $res = @{ Lines = @(); Error = 'no result'; Log = @() } }

    foreach ($l in $res.Log) { Log $l }
    if ($res.Hls -and $res.Hls -ne $script:HlsCache) { $script:HlsCache = $res.Hls; $script:HlsTime = Get-Date }
    if ($res.Frame) { $script:LastFrame = $res.Frame }
    if ($res.Error) {
        Log "song check error: $($res.Error)"
        Set-SongText "Couldn't read the song: $($res.Error)"
        if ($j.Notify) { $Tray.ShowBalloonTip(5000, 'Lofi Radio', "Couldn't read the song.", [System.Windows.Forms.ToolTipIcon]::Warning) }
        return
    }
    $lines = @($res.Lines)
    Log "OCR: $($lines -join ' | ')"
    if ($lines.Count -gt 0) {
        $text = $lines -join "`n"
        $script:SongFirst = $lines[0]
    } else {
        $text = 'No song title visible on the stream right now.'
        $script:SongFirst = $null
    }
    Set-SongText $text
    Update-Tooltip
    if ($j.Notify) { $Tray.ShowBalloonTip(6000, 'Now playing', $text, [System.Windows.Forms.ToolTipIcon]::None) }
}

# ---------- stations (which Lofi Girl live stream to play) ----------
$FallbackUrl = 'https://www.youtube.com/@LofiGirl/live'
$script:CurrentUrl = if ($Settings.VideoId) { "https://www.youtube.com/watch?v=$($Settings.VideoId)" } else { $null }
$script:Stations = @()
$script:StationJob = $null
$StationScript = @'
param($YtdlpExe)
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $YtdlpExe
$psi.Arguments = '--flat-playlist --playlist-end 20 --no-warnings --encoding utf-8 --print "%(id)s ::: %(live_status)s ::: %(title)s" https://www.youtube.com/@LofiGirl/streams'
$psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
$psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
$psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
$psi.EnvironmentVariables['PYTHONIOENCODING'] = 'utf-8'
$p = [System.Diagnostics.Process]::Start($psi)
$o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
if (-not $p.WaitForExit(90000)) { try { $p.Kill() } catch {}; return @{ Out = ''; Err = 'timeout' } }
$p.WaitForExit()
@{ Out = $o.Result; Err = $e.Result }
'@

function Start-StationRefresh([bool]$repick) {
    if ($script:StationJob) { return }
    $rs = [runspacefactory]::CreateRunspace(); $rs.Open()
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript($StationScript).AddArgument($YtdlpExe)
    $script:StationJob = @{ PS = $ps; RS = $rs; Handle = $ps.BeginInvoke(); Repick = $repick; Started = Get-Date }
    Log 'refreshing station list'
}

function Pick-Station {
    $cur = $script:Stations | Where-Object { $_.Id -eq $Settings.VideoId } | Select-Object -First 1
    if (-not $cur -and $Settings.Station) {
        $prefix = $Settings.Station.Substring(0, [Math]::Min(18, $Settings.Station.Length))
        $cur = $script:Stations | Where-Object { $_.Title.StartsWith($prefix) } | Select-Object -First 1
    }
    if (-not $cur) { $cur = $script:Stations | Where-Object { $_.Title -match '^lofi hip hop radio' } | Select-Object -First 1 }
    if (-not $cur) { $cur = $script:Stations | Select-Object -First 1 }
    $cur
}

function Select-Station($st, [bool]$play) {
    $Settings.VideoId = $st.Id
    $Settings.Station = $st.Title
    $script:CurrentUrl = "https://www.youtube.com/watch?v=$($st.Id)"
    $script:HlsCache = $null
    $script:SongFirst = $null
    Log "station: $($st.Title) ($($st.Id))"
    Save-Settings
    Update-StationUi
    if ($play) { Start-Playback }
}

function Update-StationUi {
    $name = if ($Settings.Station) { $Settings.Station } else { 'Lofi Girl Radio' }
    $short = ($name -replace '\s*[-|].*$', '')
    if ($short.Length -gt 34) { $short = $short.Substring(0, 34) + '...' }
    $lblTitle.Text = $short
    foreach ($it in $miStation.DropDownItems) {
        if ($it.Tag) { $it.Checked = ($it.Tag.Id -eq $Settings.VideoId) }
    }
}

function Build-StationMenu {
    $miStation.DropDownItems.Clear()
    foreach ($st in $script:Stations) {
        $t = $st.Title
        if ($t.Length -gt 80) { $t = $t.Substring(0, 80) + '...' }
        $it = New-Object System.Windows.Forms.ToolStripMenuItem($t)
        $it.Tag = $st
        $it.add_Click({ param($s, $e) Select-Station $s.Tag $true })
        [void]$miStation.DropDownItems.Add($it)
    }
    if ($script:Stations.Count -eq 0) { $none = $miStation.DropDownItems.Add($(if ($script:StationsChecked) { '(no live streams found)' } else { '(press Play to load the list)' })); $none.Enabled = $false }
    [void]$miStation.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $rf = $miStation.DropDownItems.Add('Refresh list')
    $rf.add_Click({ Start-StationRefresh $false })
    Update-StationUi
}

function Check-StationJob {
    $j = $script:StationJob
    if (-not $j -or -not $j.Handle.IsCompleted) { return }
    $out = ''
    try {
        foreach ($o in $j.PS.EndInvoke($j.Handle)) {
            $b = $o.psobject.BaseObject
            if ($b -is [hashtable]) { $out = [string]$b.Out; if ($b.Err) { Log "yt-dlp streams: $($b.Err.Trim())" } }
        }
    } catch { Log "station refresh failed: $_" }
    try { $j.PS.Dispose(); $j.RS.Dispose() } catch {}
    $script:StationJob = $null

    $list = @()
    foreach ($line in ($out -split "`r?`n")) {
        $parts = $line -split ' ::: ', 3
        if ($parts.Count -eq 3 -and $parts[0] -match '^[\w-]{11}$') {
            $list += [pscustomobject]@{ Id = $parts[0]; Live = $parts[1]; Title = $parts[2].Trim() }
        }
    }
    $live = @($list | Where-Object { $_.Live -eq 'is_live' })
    if ($live.Count -eq 0) { $live = @($list | Where-Object { $_.Live -notin @('was_live', 'is_upcoming', 'not_live', 'post_live') }) }
    Log "live stations: $(($live | ForEach-Object { $_.Title }) -join ' | ')"
    if ($live.Count -gt 0) { $script:Stations = $live }
    Build-StationMenu

    $stillLive = $script:Stations | Where-Object { $_.Id -eq $Settings.VideoId }
    if (-not $script:CurrentUrl -or -not $stillLive) {
        $pick = Pick-Station
        if ($pick) {
            if ($pick.Id -ne $Settings.VideoId -or -not $script:CurrentUrl) { Select-Station $pick $script:WantPlaying }
        } elseif (-not $script:CurrentUrl -and $script:WantPlaying) {
            Log 'no station list, falling back to channel /live'
            $script:CurrentUrl = $FallbackUrl
            Start-Radio
        }
    }
}

# ---------- icons ----------
# Tray icon: "music note 2" from Microsoft's Fluent UI System Icons (MIT), the line-icon set
# Windows 11 uses for its own tray icons. Pre-rendered at each size so it is pixel-exact,
# then tinted white (dark taskbar) or black (light taskbar); dimmed when paused.
function Get-LightTaskbar {
    try { return [bool]((Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -ErrorAction Stop).SystemUsesLightTheme) } catch { return $false }
}
function Get-TraySize {
    $dpi = 96
    try { $v = (Get-ItemProperty 'HKCU:\Control Panel\Desktop\WindowMetrics' -ErrorAction Stop).AppliedDPI; if ($v) { $dpi = [int]$v } } catch {}
    [int][Math]::Round(16 * $dpi / 96.0)
}
$TrayPng = @{
    16 = 'iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAAAo0lEQVR42r3TvQkCQRCG4cdTsAlLMBTMjE0UxRIErcDESrQGTcwFU1NLMPG/Bs9kg0NOWT1xYWDgm3nhXXb506mihyXWsUsltDDHDRsMkcYsT7HHDhPUMlkUIEU9R2HxCSApopD+WsE3gKgsKfpAYgF9XHB+NzQIt33NUbiggeZzVsn0M7RRxjbHuxzq9ApwzwwdnwBjrEI/eqXQxSFU51+/1AO1oyrwul7rkgAAAABJRU5ErkJggg=='
    20 = 'iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAAv0lEQVR42t3SsYlCQRSF4U8DxQp2UxEswRIswQ7WUE3UToSNF4wWDAQLEBUbWDswtQGVMZngIfJk3jNZTzZzmX/OuffyjvrAF5b4LgppY4ItTpijh5AKGuGAI2boopapJwOv6KCSuftEH6siwHAXeVc2csDfKyOHB5GVBSbVq69e0lRgKw7mGneyNPAHv2hgUcRBtkcVXDJTbsRzrsM8BwF7DFHHIH6eq2cOWtjgjDWaz4AbjKODaXxUSskO/p9uch41i6r9tfkAAAAASUVORK5CYII='
    24 = 'iVBORw0KGgoAAAANSUhEUgAAABgAAAAYCAYAAADgdz34AAABTUlEQVR42tXUv09TYRTG8Y+lk2wOIIth4x9gZCGsEqdShdKBoX8HAzEwsJIYRzdHdWHVpKGyUX4VE1YTAiQEJlPE5ZjcNLf2tr2S9Cz35s153u/zvue8h1GPJznoZ7GIl3iG6WFNjeMV3uMnHtDGRfwPFBOo4iNuY6M7fEYNz7E+KGAthA84wzbmUezISwUUMwBexHcmAN1qsJImLvZxkr+bP8VCorBTuMd1mqjQB6AWd36JTyjhKyqYxM6wJ3iHc3zAF+ziVy9RP4C0GvSMwgA1+G8Ajw2ooBW9fxKdlRugEsW+whZuMJdVXMWPcNbCt5QX2kIdY4lmaWQZFauRVMcm9hJjIvl677HRoX0b6/+MrM5OA15M5H3HYS9AN2ftjrXlgDbipPv4jaVegOMuzpopuW/CcRtHKGcp8Osuzkp5vo0yDmLONPPefPTiD+z5WN3PHI7IAAAAAElFTkSuQmCC'
    28 = 'iVBORw0KGgoAAAANSUhEUgAAABwAAAAcCAYAAAByDd+UAAAB1ElEQVR42u3WPWxOYRQH8F+rra83tOIzjY9NqKE2q4QiVBl0YUBiaTdRK5FIMGE1MFhIuihiFqOPGAwWEeEdidCSVvpazpvcPHm/79tOPcnNzf3fc8//nvP8z3Melqx5245x3MfmhSDoxD5cx3uUMtep1LmrRZIChnAMR7Ex8L94jn84jo48mWyNUr2IwOUsiriHEawK37F4N9pqhgV8xMoI9A5PMYU3gbXVNkTQV+iv4bcTlzJrOZp3DYv4lnlehkEMh0B2J/6ldoimF4eD5Aj6Av+FSTzDNlzNI5pySX9iNiOYT7gbil2e8R9vV0kLiWDe1hFM7pJOVvrrZneJRbVFJ+xqQ4zu2FlOYk304PRCEXZHGxyM/fMP9rZS0tU4g2u4gPVV/MaC7Ak2RYYngrhhG8SXZMxMx/1x4vsSc1iX4LerjafOCplNxX55Mxr6co1eW4sZ/Ejwr3GfrZfd6Qh+I8HPVsnwQeAjGawHrzEf07+mXYkABxK8P/BHCb4n1msGd3AxyEpxxKhr58N5IsGHA79V4ZuhmCDl9Z6PzFc0QtiH7/gdZdwSZMUQx0CV73qwPxS6o9neOhSjJqvSuWiP3NZR4/xyDrvwGQ/xYekE3Ij9B/h7dZTrHhsqAAAAAElFTkSuQmCC'
    32 = 'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAACFklEQVR42u3Wu2tUQRQG8N9KHmqCoF0QG4v4QkG0CYggWgQ1nVppICAJWlgIgn+CiJUIFgHFdEZQJNoYRFEUX6QSIQiKCEZTaKPie23OwrDcu+6ud5MmHwz33jl35vvmzDlzhgW0HsuwG8vnknQ1jmES31HGaNaPbQURLsJmDGAvtuR4olABS7EzCAfQk9i+4A4m0ImzeZM0KmAFDgbhdnQktpdBeBP38TP699easFEBZzAU779wNwgnMJ0zplSkgO54nsJpfKrxb09sz2CRAiqYyiHfkMREXwSnVgioYDF2JNG/KrF9xe0QOlhUfo9HTl/AVXyO70p7i/PYgyVJEJZxuUgPDCXvLyIIb+BBkNWNZgXcw1iQfqhzTKlIAedwpcEx5bwjdF4x7wLaCp6vO1KuL1z+EN9aEQNZ2BRBmZ4Fh/BjLjzQnZA/jtpfwgi2NjNhB05GhSvjIy5G+pUzKtyR6H9UVSE78Sxs442QT1adcNWtWsBY9B/OmG+4loCsLDiOXZhBP9qxJkQ1g1JSG+rCdCjuz9jn2RwPHI3+p+H2dAumwjZcr4DfMaA9w3Y9bPsyxL1JRAxHAFbIX6OrXgGVVfZm2J6HbVuGbWMiIm2vsL6RPRuNgbeSGxCciP6ZqkhP0RUrvxRtJC6vDWEl3gfZLK4lK/+DA3NxRPcmtb3S3v3rhvs/KZKHdVgbnniSXLUXUBj+AiVTh+41Ifx2AAAAAElFTkSuQmCC'
    36 = 'iVBORw0KGgoAAAANSUhEUgAAACQAAAAkCAYAAADhAJiYAAAB50lEQVR42u3XvWsUURTG4ScaiKuQFaKVjWBpoaKijWCniLHToKAQi2gpghY2glaC/4CtdiKx2GihNop2fhcBTRmI4FcU1GgSXJu7cBlmP2Znxk2xL2yxc3bu/ua955x7hr76SlUVx3ALn/GgFxBbcA6PsIh64lO6VmMfrmE6BWABr8sGWodR3MCHFIiPuImjGMb+MoAGcLbJVvzFC1zB7vDbWKUA7UlA/EINZ7Cpzb2lAMWLjqKSocpqZQO10mZMBIg/nVbZYMFVtje4dhhbE/HfeIdtRVdW7NDaqMrmiqiyvA59xVD0vY5XuBe26nnWfMkLNBS24immMInZPAvmBToS+tFCUfmQF6hWdIKuWmljwYoDGixx7WEcCmPIDzwu64866dQnMZ/Sl6Z7cXScCqd+HT/xBDNFDWjrw9NexQXsagNUjZx5iJEoNpYYVzJrHN9Tnux9i0WPR86MpMSvdws0Ht2YxfbL4fqzJuse6Aaoim9d2n4+XJ9pkV91fMkCdCKH7Tui2FgiVomG/MksQHltvx9iiwH+YHCmAbMc5u2Oldf2jXiTkm8NmImsCb29Q9vvtFijgkuhES6HVnA3vCB0pak2ti9h5/884zbgZRPbl3C6FwfvGlzE2/DW8Am3Q7fuq6+G/gGZJdtbDtjCjgAAAABJRU5ErkJggg=='
    40 = 'iVBORw0KGgoAAAANSUhEUgAAACgAAAAoCAYAAACM/rhtAAACqElEQVR42u3Yy2vVRxQH8E99JKkVQyOI4M5SDNq6URQxPtCFSH0EjH1IF65ctwtBtHQhkn9AEFy4cSNIoWoSwY0PrNgHpE2IYB/WjSCWxuiiipikbs6F4cf93Zvk3t+9QfKFWfzmnJn5zplzzpzfMIe3HO80ad0F2IJPgsNxvGq2Md7HF7iAp/g/afsq7aRIrMRe7MFWtOTotTaKYHp0+/BhGZ3nuIYRnGzU0R3E+TJHV2p/42xYs2TFNYn8YBHEduIGXpchNI5bOIrOnPGriyY4mCH1NALgEDqmMH5KBGvxwdJRDeEr/BCWq4ZWbI+NTMmpa8UfuFlFZyl2hA/ux5LpRF1R+CgI7cVGzMvIJ8v0FUpwPjZFzuvGqjI6o7iOfvyFO40g2ImL2JVzdCNBqA8/YSJJMw054o+jlTAeRPpwCb/XmvnrgX8jJ/bjctwWdbuaasVAXGuTRUTavDrM8aIocvUiWChmPcEFDVrnXWzAMjzBz7OF4MIo579Ge6Ym/L7ZBBdGytldRtaOw832wRMJuV/Rg/VRWg3Va5EO9OLPqNte4Ta+xL3ou5jjc89CPohFGfl7GK61YF2LRzklfNrKEdyWyA/kzP9ZLQVrB65iRXz/GJZbFAsur7K5ZZl6sRzuZ0qvaeFUsrtjGdmSIDtVC/bkrPF5orN5ugTvx8C7OfIPomzKI9iW+OBv4XMpFkcZVvqXaZ0uwfEY3FtB50EFgvBtYqHh8Ll1YbmRRHZ8JgHyXww+XeFN50nonKuQBweqBNiVmebiGzHB45wqeX+yyJEqF8E3GMsQG4s8OeOLIk0Bt8PnSpbrTl4QRjNXWB7a0BXppCu+a36W+y4hOYmH+Cfpm8Cnzax0WnAmida0jRb1XDGTB8zOyGWr8BK/ROQ+N4c51I43tPnLg8BEqJMAAAAASUVORK5CYII='
    48 = 'iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACPklEQVR42u3ZS29NYRQG4MetUgQh0guNIcHM1MjApCVNXJN20JFfgDBzCanrwMzUQCSGfgGJGYlLtS7BP9AbodVi4JN82Tk9e5/u7Zzd2G+yZuustd7vvHut9e1NhQoVyoQ9OIcnmMH1shfchgO4jU/4lbAfZSx6M47iLiZqFJ200kljvk6xk3hQBgIrsQ/DeJNywh9xBwexOvy+JQSySmMOT3EeexeI1XQCN1OkMY77GAxE09B0AnM1in4XiO3HqgbjNZ1AnPAUdiwyzm6cbTWBRrAietjHWtlGG0m4KXrYx8syB9IS7sRpPFrgeWn5HEgmjKXxeinMgTjhPXxOmQOPcQa7ytiFatkXPMRJdJa9jf61D5E02v6XOdAwgWUFEigyZuZ4y5f6Fa4iUBFYogS24WqY0rPBRnAFXa0oqJG+PRAG20JDb6rM2+ggfmaY3KUksBXTkd8IetEerA+j/4rAdtzC+3CC89GVsSdjwmuJ4tfX8NlQ42KTG0P4mrKoZUkYr9W9dfwOFUlgqEDNzkQ+7XX81hVFoCdxunk1GxNYk5HAtzwEbhSs2VhCfXX8+iO/F3kIjBas2eHIZzSQT2Ij3kZ+l/MQmC1Ys92JNjoWyK8NMfoTxU9mvL01VbMDGZvCPI7n7UAji9Ds84yrxFTKKpG7eGGxalSzlzLG7g7xX4Z/+jteBc13KghdiZNK0+wEOsq2bp9IeW0ea/ZIWe8Mx1I+WEzgcNkvPh246M+Xlelgz3ABW1SoUKFl+A0lAqUPMxZgmQAAAABJRU5ErkJggg=='
    64 = 'iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAEE0lEQVR42u2bW4hNURjHf8dtRiLEkHsYKTEuDbkVymgyw7hMvFBKMXmZBzXyjIZHTUrJA82415gZjRQGKSKDFzSux4hynzHkzOV42J/arfaZs/Y+e7P3Oftf62E669trffdvfWsNhAgRIkQGo28a8NAHyAd2AtuANuBVuituELAOOAZ8AOKmEQNy05HpCUAZ0Aj8UphWx0bdj/bzOdMzgCKgGFgERDTpIkEVwEBgsTC8ARibCYF4FLAVOAv8SGLa5vEaOCrCqlN+K/W7BTgx7R6gGWgA6oEHwizAFqcb6edz0/4JXBOG64H3bm/MawGsAsqBZUC2Js0L0XIDcFPSml34Igjmitb6J5nXDdwGLsn8Jw7WivvRAvJ6Yf4bcFm03Ah8+V8R2EsBqGb4ETghmr4FdLlUyi8Bpvk9CAI0AbtdKoNXSBZZK2nUsUv4vRL8i0lAgWSRAmBAULJAKie8OcJwETAviDHALgZL2iwCVgMjNOk+SybJCeJZYKIwXQysBLI06V6aKsIbQLVS/vo2BqimPVdTW93AHWH4IvA0iC6wVErZHM35H6VGqAeuSKeHIB+HR9s07aYUaoXApMEu4K4wXAs8S6dKMBE+AddF07U2TTvQAmjG6Ondk7O9L/AvBfBczN13FVdGIxRAKIBQAJmNoPQDsoFZwDj5uxV4BPxOdwHMAvYAJRitdZSWeS1Q6dfNlyq3NWex1+urlFI52Q1RlxycAnUzlGxPpzEuUHSFNSKdXOBAAuajUk5HpKcw3u+By4kLzJbmh5nuDVConPEj0lCJJnCLUq/T4DzgCMYtTkwWbce44dkDjHT43QplT2+AhdIYiSvn/Qb57e2/1GoOcF4jMP3AuACxYwHZEtnNNIUaeypOxQLsYLpoJO5wJBPAfAvT12ltRcQKPHWBURh9uQkeWpca1B5qtrbiUhR5WgpXWWzwPsZjpOHynani/1/x5m7RDmJuamauhTkf7yWFTgRaHLjAAmV+1IYLvFNoXb1JOqx8/J5G/TAT6HQhCBZp7K9EoWnHxbtDxL/MC+hWaOcc1AGnLKxgbJK40arQnHA7OKmPEodp0pU5EECeRf0flVSnFkIlFsx3YjzAchU9yiK6gXOzQndak+5QgjTaivEcrs7C5/+OfXjUxzcvMlmTbq9CV2XjfHLBQZ1xxqvH31eVhSo0I3OzQrfd5iHtoI3j8H4vX76XKwt+kVTXG3ZYbHIMzh5a1QAdFox3YFyLz/S6/h8qxY158ZYEC0eE+ZgyvybFPWRh/E/Aeoxn8vk23h26gl0WGuiUVLcT2CQ+32wxr03DYnyPCHDSQWDqxHjJRbp0kI/YYP47sIY0RGECUzdrvTooZh9J8ZC0HJgCDMHozD6W7s0HQoQIESKE//EHGli3QTXMrLEAAAAASUVORK5CYII='
}
function New-TrayIcon([int]$alpha) {
    $size = Get-TraySize
    $key = ($TrayPng.Keys | Sort-Object | Where-Object { $_ -ge $size } | Select-Object -First 1)
    if (-not $key) { $key = ($TrayPng.Keys | Sort-Object | Select-Object -Last 1) }
    $ms = New-Object System.IO.MemoryStream (, [Convert]::FromBase64String($TrayPng[$key]))
    $src = New-Object System.Drawing.Bitmap $ms
    $c = if ($script:LightTaskbar) { 0.0 } else { 1.0 }
    $cm = New-Object System.Drawing.Imaging.ColorMatrix
    $cm.Matrix00 = 0; $cm.Matrix11 = 0; $cm.Matrix22 = 0
    $cm.Matrix40 = $c; $cm.Matrix41 = $c; $cm.Matrix42 = $c
    $cm.Matrix33 = $alpha / 255.0; $cm.Matrix44 = 1
    $attr = New-Object System.Drawing.Imaging.ImageAttributes
    $attr.SetColorMatrix($cm)
    $bmp = New-Object System.Drawing.Bitmap $size, $size
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.DrawImage($src, (New-Object System.Drawing.Rectangle(0, 0, $size, $size)), 0, 0, $src.Width, $src.Height, [System.Drawing.GraphicsUnit]::Pixel, $attr)
    $g.Dispose(); $src.Dispose(); $ms.Dispose()
    if (-not $script:IconLogged) { $script:IconLogged = $true; Log "tray icon: fluent music_note_2, ${size}px (from ${key}px)" }
    [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

function Build-Icons {
    $script:LightTaskbar = Get-LightTaskbar
    $script:IconPlaying = New-TrayIcon 255
    $script:IconStopped = New-TrayIcon 110
    try {
        $sz = Get-TraySize
        Log "tray icon size ${sz}px, light taskbar: $($script:LightTaskbar)"
        $script:IconPlaying.ToBitmap().Save((Join-Path $AppDir 'tray-icon.png'), [System.Drawing.Imaging.ImageFormat]::Png)
    } catch { Log "icon save failed: $_" }
}
Build-Icons

# ---------- control panel ----------
$Bg = [System.Drawing.Color]::FromArgb(32, 32, 36)
$BtnBg = [System.Drawing.Color]::FromArgb(58, 58, 66)
$Fg = [System.Drawing.Color]::White
$Dim = [System.Drawing.Color]::FromArgb(160, 160, 170)

$Panel = New-Object System.Windows.Forms.Form
$Panel.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$Panel.ShowInTaskbar = $false
$Panel.TopMost = $true
$Panel.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$Panel.Size = New-Object System.Drawing.Size(340, 230)
$Panel.BackColor = $Bg
$Panel.ForeColor = $Fg
$Panel.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$Panel.KeyPreview = $true

function New-Label($text, $x, $y, $w, $h, $color, $font) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text; $l.Location = New-Object System.Drawing.Point($x, $y); $l.Size = New-Object System.Drawing.Size($w, $h)
    $l.ForeColor = $color
    if ($font) { $l.Font = $font }
    $Panel.Controls.Add($l); $l
}
function New-Button($text, $x, $y, $w) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text; $b.Location = New-Object System.Drawing.Point($x, $y); $b.Size = New-Object System.Drawing.Size($w, 30)
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.FlatAppearance.BorderSize = 0
    $b.BackColor = $BtnBg; $b.ForeColor = $Fg
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $Panel.Controls.Add($b); $b
}

$lblTitle = New-Label 'Lofi Girl Radio' 14 10 200 22 $Fg (New-Object System.Drawing.Font('Segoe UI Semibold', 11))
$lblState = New-Label '' 220 13 106 20 $Dim $null
$lblState.TextAlign = [System.Drawing.ContentAlignment]::TopRight
$lblSong = New-Label "Click 'What's playing?' to see the current song." 14 38 312 66 $Fg $null
$btnPlay = New-Button 'Pause' 14 110 90
$btnSong = New-Button "What's playing?" 110 110 130
$btnFrame = New-Button 'Frame' 246 110 80
$lblVol = New-Label 'Volume' 14 156 90 20 $Dim $null
$Track = New-Object System.Windows.Forms.TrackBar
$Track.Minimum = 0; $Track.Maximum = 100; $Track.TickStyle = [System.Windows.Forms.TickStyle]::None
$Track.SmallChange = 5; $Track.LargeChange = 10
$Track.AutoSize = $false
$Track.Location = New-Object System.Drawing.Point(100, 152); $Track.Size = New-Object System.Drawing.Size(226, 30)
$Track.BackColor = $Bg
$Panel.Controls.Add($Track)
$lblHint = New-Label 'Ctrl+Alt+P pause  |  Ctrl+Alt+Up/Down volume  |  Ctrl+Alt+S song' 14 196 320 20 $Dim (New-Object System.Drawing.Font('Segoe UI', 7.5))

$script:PanelHiddenAt = Get-Date '2000-01-01'
$script:InTrackUpdate = $false
$script:SettingsDirty = $false

function Set-SongText([string]$t) { $lblSong.Text = $t }

function Update-Tooltip {
    $state = if ($script:WantPlaying) { 'playing' } else { 'paused' }
    $t = "Lofi Radio ($state, vol $($Settings.Volume)%)"
    if ($script:SongFirst) { $t = "$($script:SongFirst)`n$t" }
    if ($t.Length -gt 63) { $t = $t.Substring(0, 63) }
    $Tray.Text = $t
}

function Update-UiState {
    if ($script:WantPlaying) {
        $btnPlay.Text = 'Pause'; $lblState.Text = 'live'; $Tray.Icon = $script:IconPlaying; $miPlay.Text = 'Pause'
    } else {
        $btnPlay.Text = 'Play'; $lblState.Text = 'paused'; $Tray.Icon = $script:IconStopped; $miPlay.Text = 'Play'
    }
    Update-Tooltip
}

function Set-Volume([int]$v) {
    $v = [Math]::Max(0, [Math]::Min(100, $v))
    $Settings.Volume = $v
    [void](Send-Mpv @('set_property', 'volume', $v))
    if ($Track.Value -ne $v) { $script:InTrackUpdate = $true; $Track.Value = $v; $script:InTrackUpdate = $false }
    $lblVol.Text = "Volume $v%"
    Update-Tooltip
    $script:SettingsDirty = $true
}

# pause = stop the stream (no data used while paused); play = reconnect to live
function Start-Playback {
    Log 'play'
    $script:WantPlaying = $true; $script:FailCount = 0; $script:RestartAt = $null
    # check the station list once per session, only when the user actually plays
    if (-not $script:StationsChecked) { $script:StationsChecked = $true; Start-StationRefresh $false }
    if ($script:CurrentUrl) {
        # same station and the player is just paused: resume it (live.lua returns to the live point)
        $resumed = $false
        if ((Test-MpvAlive) -and $script:MpvUrl -eq $script:CurrentUrl) { $resumed = Send-Mpv @('set_property', 'pause', $false) }
        if (-not $resumed) { Start-Radio }
    } else { Set-SongText 'Finding the Lofi Girl stream...' }
    Update-UiState
}
function Stop-Playback {
    Log 'paused'
    $script:WantPlaying = $false; $script:RestartAt = $null
    # pause the player instead of closing it, so headphones and the Windows media panel can resume it;
    # live.lua stops downloading while paused
    if (-not (Send-Mpv @('set_property', 'pause', $true))) { Stop-Radio }
    Update-UiState
}
function Toggle-Play { if ($script:WantPlaying) { Stop-Playback } else { Start-Playback } }

function Show-Panel {
    $wa = [System.Windows.Forms.Screen]::FromPoint([System.Windows.Forms.Cursor]::Position).WorkingArea
    $Panel.Location = New-Object System.Drawing.Point(($wa.Right - $Panel.Width - 12), ($wa.Bottom - $Panel.Height - 12))
    $Panel.Show()
    $Panel.Activate()
    $Track.Focus() | Out-Null
}

$Panel.add_Deactivate({ $Panel.Hide(); $script:PanelHiddenAt = Get-Date })
$Panel.add_KeyDown({ param($s, $e) if ($e.KeyCode -eq 'Escape') { $Panel.Hide() } })
$Panel.add_Paint({ param($s, $e)
        $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(70, 70, 80))
        $e.Graphics.DrawRectangle($pen, 0, 0, $Panel.Width - 1, $Panel.Height - 1); $pen.Dispose() })
$btnPlay.add_Click({ Toggle-Play })
$btnSong.add_Click({ Start-SongCheck $false })
$btnFrame.add_Click({
        if ($script:LastFrame -and (Test-Path $script:LastFrame)) { Start-Process $script:LastFrame }
        else { Set-SongText "No frame yet - click 'What's playing?' first." } })
$Track.add_ValueChanged({ if (-not $script:InTrackUpdate) { Set-Volume $Track.Value } })

# ---------- tray ----------
$Menu = New-Object System.Windows.Forms.ContextMenuStrip
$miStation = New-Object System.Windows.Forms.ToolStripMenuItem('Station')
[void]$Menu.Items.Add($miStation)
$miPlay = $Menu.Items.Add('Pause')
$miSong = $Menu.Items.Add("What's playing?")
$miAuto = New-Object System.Windows.Forms.ToolStripMenuItem('Auto-check song every 3 min')
$miAuto.CheckOnClick = $true
$miAuto.Checked = [bool]$Settings.AutoSong
[void]$Menu.Items.Add($miAuto)
[void]$Menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$miStartup = New-Object System.Windows.Forms.ToolStripMenuItem('Start with Windows (paused)')
$miStartup.CheckOnClick = $true
$miStartup.Checked = [bool]$Settings.RunAtStartup
[void]$Menu.Items.Add($miStartup)
$miFolder = $Menu.Items.Add('Open app folder')
$miQuit = $Menu.Items.Add('Quit')

$Tray = New-Object System.Windows.Forms.NotifyIcon
$Tray.Icon = $script:IconStopped
$Tray.Text = 'Lofi Radio'
$Tray.ContextMenuStrip = $Menu
$Tray.Visible = $true

$Tray.add_MouseClick({ param($s, $e)
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
            if ($Panel.Visible) { $Panel.Hide() }
            elseif (((Get-Date) - $script:PanelHiddenAt).TotalMilliseconds -gt 300) { Show-Panel }
        } })
$miPlay.add_Click({ Toggle-Play })
$miSong.add_Click({ Start-SongCheck $true })
$miAuto.add_CheckedChanged({ $Settings.AutoSong = $miAuto.Checked; $script:NextAutoSong = Get-Date; Save-Settings })
$miFolder.add_Click({ Start-Process explorer.exe $AppDir })
$miStartup.add_CheckedChanged({ $Settings.RunAtStartup = $miStartup.Checked; Save-Settings; Ensure-Shortcuts })

# ---------- Start menu + Startup shortcuts ----------
function Ensure-Shortcuts {
    try {
        $ico = Join-Path $AppDir 'LofiRadio.ico'
        $vbs = Join-Path $AppDir 'Lofi Radio.vbs'
        $sh = New-Object -ComObject WScript.Shell
        $wscript = Join-Path $env:WINDIR 'System32\wscript.exe'
        $startLnk = Join-Path ([Environment]::GetFolderPath('Programs')) 'Lofi Radio.lnk'
        $bootLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'Lofi Radio.lnk'
        foreach ($it in @(@{ Path = $startLnk; Args = "`"$vbs`""; Want = $true },
                @{ Path = $bootLnk; Args = "`"$vbs`" /startup"; Want = [bool]$Settings.RunAtStartup })) {
            if ($it.Want) {
                $l = $sh.CreateShortcut($it.Path)
                $l.TargetPath = $wscript
                $l.Arguments = $it.Args
                $l.WorkingDirectory = $AppDir
                $l.IconLocation = "$ico,0"
                $l.Description = 'Lofi Girl radio in the system tray'
                $l.Save()
            } elseif (Test-Path $it.Path) { Remove-Item $it.Path -Force }
        }
    } catch { Log "shortcut setup failed: $_" }
}

function Quit-App {
    try { Stop-Radio } catch {}
    try { Save-Settings } catch {}
    try { $Hotkeys.Dispose() } catch {}
    $Tray.Visible = $false
    $Tray.Dispose()
    [System.Windows.Forms.Application]::Exit()
}
$miQuit.add_Click({ Quit-App })

# ---------- global hotkeys ----------
Add-Type -ReferencedAssemblies System.Windows.Forms -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public class LofiHotkeyEventArgs : EventArgs { public int Id; public LofiHotkeyEventArgs(int id) { Id = id; } }
public class LofiHotkeys : NativeWindow, IDisposable {
    [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr hWnd, int id, uint mod, uint vk);
    [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr hWnd, int id);
    public event EventHandler<LofiHotkeyEventArgs> Pressed;
    public event EventHandler SettingChanged;
    public LofiHotkeys() { CreateHandle(new CreateParams()); }
    public bool Register(int id, uint mod, uint vk) { return RegisterHotKey(Handle, id, mod | 0x4000, vk); }
    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x0312 && Pressed != null) Pressed(this, new LofiHotkeyEventArgs(m.WParam.ToInt32()));
        // WM_SETTINGCHANGE / WM_DWMCOLORIZATIONCOLORCHANGED / WM_THEMECHANGED: light/dark mode switched
        if ((m.Msg == 0x001A || m.Msg == 0x0320 || m.Msg == 0x031A) && SettingChanged != null) SettingChanged(this, EventArgs.Empty);
        base.WndProc(ref m);
    }
    public void Dispose() { for (int i = 1; i <= 8; i++) UnregisterHotKey(Handle, i); DestroyHandle(); }
}
'@
$Hotkeys = New-Object LofiHotkeys
$CtrlAlt = 0x0002 -bor 0x0001
$hkList = @(
    @{ Id = 1; Mod = 0; Vk = 0xB3; Name = 'Media Play/Pause'; Enabled = [bool]$Settings.MediaKey },
    @{ Id = 2; Mod = $CtrlAlt; Vk = 0x26; Name = 'Ctrl+Alt+Up'; Enabled = $true },
    @{ Id = 3; Mod = $CtrlAlt; Vk = 0x28; Name = 'Ctrl+Alt+Down'; Enabled = $true },
    @{ Id = 4; Mod = $CtrlAlt; Vk = 0x53; Name = 'Ctrl+Alt+S'; Enabled = $true },
    @{ Id = 5; Mod = $CtrlAlt; Vk = 0x50; Name = 'Ctrl+Alt+P'; Enabled = $true }
)
foreach ($hk in $hkList) {
    if ($hk.Enabled) {
        $ok = $Hotkeys.Register($hk.Id, [uint32]$hk.Mod, [uint32]$hk.Vk)
        Log "hotkey $($hk.Name): $(if ($ok) { 'ok' } else { 'FAILED (used by another app)' })"
    }
}
# light/dark switch: react the moment Windows announces it, then keep re-checking for a few
# seconds because the registry value can land a moment after the announcement
function Check-Theme([string]$why) {
    if ((Get-LightTaskbar) -ne $script:LightTaskbar) {
        Build-Icons; Update-UiState
        Log "taskbar theme changed ($why)"
    }
}
$script:ThemeWatchUntil = Get-Date
$script:LastThemePoll = Get-Date
$Hotkeys.add_SettingChanged({ $script:ThemeWatchUntil = (Get-Date).AddSeconds(5); Check-Theme 'instant' })
$Hotkeys.add_Pressed({ param($s, $e)
        switch ($e.Id) {
            1 { Toggle-Play }
            5 { Toggle-Play }
            2 { Set-Volume ($Settings.Volume + 5) }
            3 { Set-Volume ($Settings.Volume - 5) }
            4 { Start-SongCheck $true }
        } })

# ---------- watchdog timer ----------
$Timer = New-Object System.Windows.Forms.Timer
$Timer.Interval = 200
$Timer.add_Tick({
        try {
            Check-SongJob
            Check-ResolveJob
            Sync-PlayerState
            Check-StationJob
            if (((Get-Date) - $script:LastReloadCheck).TotalSeconds -ge 3) {
                $script:LastReloadCheck = Get-Date
                if ((Get-Item $PSCommandPath).LastWriteTime -gt $script:ScriptTime) {
                    Log 'script updated, restarting'
                    $vbs = Join-Path $AppDir 'Lofi Radio.vbs'
                    $wasPlaying = $script:WantPlaying
                    Quit-App
                    $Mutex.ReleaseMutex(); $Mutex.Dispose()
                    $vbsArgs = if ($wasPlaying) { "`"$vbs`"" } else { "`"$vbs`" /startup" }
                    Start-Process (Join-Path $env:WINDIR 'System32\wscript.exe') $vbsArgs
                    return
                }
            }
            if ($PlayEvent.WaitOne(0)) {
                if (-not $script:WantPlaying) { Start-Playback }
                else { $Tray.ShowBalloonTip(3000, 'Lofi Radio', 'Already playing - controls are in the tray.', [System.Windows.Forms.ToolTipIcon]::None) }
            }
            if ((Get-Date) -lt $script:ThemeWatchUntil) { Check-Theme 'follow-up' }
            elseif (((Get-Date) - $script:LastThemePoll).TotalSeconds -ge 1) { $script:LastThemePoll = Get-Date; Check-Theme 'poll' }
            if ($script:WantPlaying -and $script:Mpv -and $script:Mpv.HasExited) {
                Log "mpv exited (code $($script:Mpv.ExitCode))"
                $script:AudioUrl = $null
                $script:Mpv = $null
                $script:FailCount++
                if ($script:FailCount -eq 2) { Start-StationRefresh $false }
                if ($script:FailCount -gt 5) {
                    Stop-Playback
                    $Tray.ShowBalloonTip(6000, 'Lofi Radio', 'Stream keeps failing. Check your internet and press Play.', [System.Windows.Forms.ToolTipIcon]::Warning)
                } else {
                    $script:RestartAt = (Get-Date).AddSeconds(3 * $script:FailCount)
                }
            }
            if ($script:WantPlaying -and -not $script:Mpv -and $script:RestartAt -and (Get-Date) -ge $script:RestartAt) {
                $script:RestartAt = $null; Start-Radio
            }
            if ($script:Mpv -and $script:MpvStarted -and ((Get-Date) - $script:MpvStarted).TotalSeconds -gt 90) { $script:FailCount = 0 }
            if ($Settings.AutoSong -and $script:WantPlaying -and (Get-Date) -ge $script:NextAutoSong) {
                $script:NextAutoSong = (Get-Date).AddMinutes(3)
                Start-SongCheck $false
            }
            if ($script:SettingsDirty) { $script:SettingsDirty = $false; Save-Settings }
        } catch { Log "timer error: $_" }
    })

# ---------- go ----------
$ErrorActionPreference = 'Continue'
$Track.Value = [int]$Settings.Volume
$lblVol.Text = "Volume $($Settings.Volume)%"
Build-StationMenu
Ensure-Shortcuts
Update-UiState
if (-not $Startup) { Start-Playback } else { Set-SongText 'Paused. Press Play to start the stream.' }
$Timer.Start()
if ($Settings.InstallTip) {
    $Tray.ShowBalloonTip(8000, 'Lofi Radio', 'Lives in the tray. Find it in the Start menu as "Lofi Radio". Right-click the icon for options.', [System.Windows.Forms.ToolTipIcon]::Info)
    $Settings.InstallTip = $false
    Save-Settings
}
[System.Windows.Forms.Application]::Run()
Log '--- Lofi Radio stopped ---'
