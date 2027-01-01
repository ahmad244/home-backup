<#
.SYNOPSIS
    Tray icon and panel for home-backup.ps1: status, progress, Back up now, Test run,
    schedule and pause, skip next run, upload speed slider, logs.

.DESCRIPTION
    Click the tray icon (left) to open the panel; click anywhere else or press Esc to close it.
    Right-click the icon for a short menu (open panel, back up now, exit).

    Tray icon:  blue ring  = backing up (fills up with the progress)
                green tick = up to date          red !   = last backup failed
                gray pause = paused              amber ! = skipped / stopped / waiting / no backup for 2+ days
                gray dot   = no backup yet
    The panel follows the Windows light/dark setting.

    Closing the tray icon does NOT stop the schedule; it only hides the controls.
    Started at logon by the "HomeBackupTray" scheduled task; Start menu > Home Backup reopens it.
    Must run in STA mode (the .vbs launcher passes -STA).
#>

# ---------------------------- SETTINGS ---------------------------------------
# Read from settings.json next to this script (written by the installer)
$cfg           = Get-Content (Join-Path $PSScriptRoot "settings.json") -Raw | ConvertFrom-Json
$ScriptsDir    = $PSScriptRoot
$StateDir      = Join-Path $PSScriptRoot "logs"
$BackupScript  = Join-Path $PSScriptRoot "home-backup.ps1"
$ExcludesFile  = $cfg.ExcludesFile
$TaskName      = $cfg.TaskName
$OneDriveUrl   = $cfg.WebUrl
$DestText      = "$($cfg.RemoteName) - $($cfg.RemoteFolder)"
$IntervalHours = [int]$cfg.IntervalHours
$KeepDays      = [int]$cfg.KeepHistoryDays
$StaleHours    = [Math]::Max(48, 2 * $IntervalHours + 12)   # warn when the last good backup is older than this
# -----------------------------------------------------------------------------

$StateFile = Join-Path $StateDir "home-backup.state.json"
$PauseFlag = Join-Path $StateDir "home-backup.paused"     # empty = paused until resumed; "until=<time>" = timed pause
$SkipFlag  = Join-Path $StateDir "home-backup.skip-next"
$StopFlag  = Join-Path $StateDir "home-backup.stop"
$SlowFlag  = Join-Path $StateDir "home-backup.slow"       # older on/off switch
$SpeedFile = Join-Path $StateDir "home-backup.speed"      # upload speed limit, e.g. "512k"; no file = full speed
$HistoryFile = Join-Path $StateDir "home-backup.history.json"   # keep points: {"points":[1,7],"approved":true}
$BackupsFile = Join-Path $StateDir "home-backup.backups.json"   # real backups saved by the backup script
$ErrorLog  = Join-Path $StateDir "home-backup-tray.error.log"

# --- Single instance ----------------------------------------------------------
$script:trayMutex = New-Object System.Threading.Mutex($false, "Local\home-backup-tray")
if (-not $script:trayMutex.WaitOne(0)) { exit 0 }
New-Item -ItemType Directory -Force -Path $StateDir | Out-Null

try {

# --- Native helpers: sharp text on high-DPI screens, icon clean-up, focus ------
if (-not ("HbWin" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class HbWin {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool DestroyIcon(IntPtr handle);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
}
"@
}
[void][HbWin]::SetProcessDPIAware()

Add-Type -AssemblyName System.Windows.Forms, System.Drawing, PresentationFramework, PresentationCore, WindowsBase

$script:dot = " $([char]0x00B7) "     # middle dot separator

# =============================================================================
# Tray icons (drawn, not files)
# =============================================================================
$script:stateColors = @{
    ok      = [System.Drawing.Color]::FromArgb(46, 160, 67)
    running = [System.Drawing.Color]::FromArgb(0, 120, 215)
    failed  = [System.Drawing.Color]::FromArgb(209, 52, 56)
    paused  = [System.Drawing.Color]::FromArgb(128, 128, 128)
    warn    = [System.Drawing.Color]::FromArgb(230, 160, 0)
    never   = [System.Drawing.Color]::FromArgb(150, 150, 150)
}
function New-TrayIcon([string]$kind, [int]$pct = 0) {
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)
    $col = $script:stateColors[$kind]
    if ($kind -eq "running") {
        $track = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(150, 140, 140, 140)), 6
        $arc   = New-Object System.Drawing.Pen $col, 6
        $arc.StartCap = [System.Drawing.Drawing2D.LineCap]::Round; $arc.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
        $g.DrawEllipse($track, 4, 4, 24, 24)
        $g.DrawArc($arc, [single]4, [single]4, [single]24, [single]24, [single]-90, [single][Math]::Max(15, 360 * [Math]::Min(100, $pct) / 100))
        $b = New-Object System.Drawing.SolidBrush $col
        $g.FillEllipse($b, 12, 12, 8, 8)
        $track.Dispose(); $arc.Dispose(); $b.Dispose()
    } else {
        $b = New-Object System.Drawing.SolidBrush $col
        $g.FillEllipse($b, 1, 1, 30, 30)
        $w = New-Object System.Drawing.Pen ([System.Drawing.Color]::White), 4
        $w.StartCap = [System.Drawing.Drawing2D.LineCap]::Round; $w.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
        $wb = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::White)
        switch ($kind) {
            "ok"     { $g.DrawLines($w, [System.Drawing.Point[]]@((New-Object System.Drawing.Point 9, 16), (New-Object System.Drawing.Point 14, 21), (New-Object System.Drawing.Point 23, 11))) }
            "paused" { $g.FillRectangle($wb, 10, 9, 4, 14); $g.FillRectangle($wb, 18, 9, 4, 14) }
            "never"  { $g.FillEllipse($wb, 12, 12, 8, 8) }
            default  { $g.DrawLine($w, 16, 8, 16, 17); $g.FillEllipse($wb, [single]13.5, [single]20.5, [single]5, [single]5) }
        }
        $b.Dispose(); $w.Dispose(); $wb.Dispose()
    }
    $g.Dispose()
    $h = $bmp.GetHicon()
    $icon = ([System.Drawing.Icon]::FromHandle($h)).Clone()
    [void][HbWin]::DestroyIcon($h)
    $bmp.Dispose()
    return $icon
}
$script:icons = @{}
foreach ($k in "ok", "failed", "paused", "warn", "never") { $script:icons[$k] = New-TrayIcon $k }
$script:runIcon = $null; $script:runIconPct = -1
function Get-RunningIcon([int]$pct) {
    $pct = [Math]::Max(0, [Math]::Min(100, $pct))
    if ($pct -ne $script:runIconPct -or -not $script:runIcon) {
        $old = $script:runIcon
        $script:runIcon = New-TrayIcon "running" $pct
        $script:runIconPct = $pct
        $script:tray.Icon = $script:runIcon
        if ($old) { $old.Dispose() }
    }
    return $script:runIcon
}

# =============================================================================
# Helpers
# =============================================================================
function Get-State {
    try { if (Test-Path $StateFile) { return (Get-Content $StateFile -Raw -ErrorAction Stop | ConvertFrom-Json) } } catch {}
    return $null
}
function Format-When($when) {
    if (-not $when) { return "never" }
    try {
        $d = [datetime]$when
        if ($d.Date -eq (Get-Date).Date) { return "today " + $d.ToString("HH:mm") }
        if ($d.Date -eq (Get-Date).Date.AddDays(1)) { return "tomorrow " + $d.ToString("HH:mm") }
        if ($d.Date -eq (Get-Date).Date.AddDays(-1)) { return "yesterday " + $d.ToString("HH:mm") }
        return $d.ToString("ddd d MMM HH:mm")
    } catch { return "$when" }
}
function Format-Span([TimeSpan]$t) {
    if ($t.TotalDays -ge 1)  { return "{0}d {1}h" -f [int][Math]::Floor($t.TotalDays), $t.Hours }
    if ($t.TotalHours -ge 1) { return "{0}h {1}m" -f $t.Hours, $t.Minutes }
    return "{0} min" -f [Math]::Max(1, [int][Math]::Ceiling($t.TotalMinutes))
}
function Format-Ago($when) {
    if (-not $when) { return "Never" }
    try { $d = [datetime]$when } catch { return "$when" }
    $t = (Get-Date) - $d
    if ($t.TotalMinutes -lt 1) { return "Just now" }
    if ($t.TotalMinutes -lt 60) { return "{0} min ago" -f [int][Math]::Floor($t.TotalMinutes) }
    if ($t.TotalHours -lt 24) { $h = [int][Math]::Floor($t.TotalHours); return "$h hour$(if ($h -ne 1) { 's' }) ago" }
    if ($d.Date -eq (Get-Date).Date.AddDays(-1)) { return "Yesterday" }
    return "$([int][Math]::Floor($t.TotalDays)) days ago"
}
# rclone speed like "186.693 KiB/s" -> "187 KB/s (1.5 Mbit/s)"
function Format-Speed([string]$s) {
    if ($s -notmatch '^([\d.]+)\s*(B|KiB|MiB|GiB)/s$') { return $s }
    $n = [double]$Matches[1]
    switch ($Matches[2]) { 'KiB' { $n *= 1KB } 'MiB' { $n *= 1MB } 'GiB' { $n *= 1GB } }
    $main = $(if ($n -ge 1MB) { "{0:N1} MB/s" -f ($n / 1MB) } elseif ($n -ge 1KB) { "{0:N0} KB/s" -f ($n / 1KB) } else { "{0:N0} B/s" -f $n })
    $mbit = $n * 8 / 1e6
    return "$main ($(if ($mbit -ge 10) { '{0:N0}' -f $mbit } else { '{0:N1}' -f $mbit }) Mbit/s)"
}
function Format-Bytes([double]$b) {
    if ($b -lt 1KB) { return "{0:N0} B" -f $b }
    if ($b -lt 1MB) { return "{0:N0} KB" -f ($b / 1KB) }
    if ($b -lt 100MB) { return "{0:N1} MB" -f ($b / 1MB) }
    if ($b -lt 1GB) { return "{0:N0} MB" -f ($b / 1MB) }
    if ($b -lt 10GB) { return "{0:N2} GB" -f ($b / 1GB) }
    if ($b -lt 1TB) { return "{0:N1} GB" -f ($b / 1GB) }
    return "{0:N2} TB" -f ($b / 1TB)
}
function Format-Size([string]$s) {
    if ($s -notmatch '^([\d.]+)\s*(B|KiB|MiB|GiB|TiB)$') { return $s }
    $n = [double]$Matches[1]
    switch ($Matches[2]) { 'KiB' { $n *= 1KB } 'MiB' { $n *= 1MB } 'GiB' { $n *= 1GB } 'TiB' { $n *= 1TB } }
    return Format-Bytes $n
}
# rclone ETA like "2w2d12h", "6h33m35s" -> TimeSpan (or $null if unknown)
function ConvertFrom-RcloneEta([string]$eta) {
    if ($eta -notmatch '^(\d+[wdhms])+$') { return $null }
    $sec = 0
    foreach ($m in [regex]::Matches($eta, '(\d+)([wdhms])')) {
        $mult = switch ($m.Groups[2].Value) { 'w' { 604800 } 'd' { 86400 } 'h' { 3600 } 'm' { 60 } default { 1 } }
        $sec += [double]$m.Groups[1].Value * $mult
    }
    return [TimeSpan]::FromSeconds($sec)
}
function Test-BackupRunning($state) {
    if (-not $state -or $state.status -ne "running" -or -not $state.pid) { return $false }
    return [bool](Get-Process -Id $state.pid -ErrorAction SilentlyContinue)
}
# Returns the network name when the connection is metered; else $null
function Test-Metered {
    try {
        [void][Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType = WindowsRuntime]
        $np = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
        if (-not $np) { return $null }
        $c = $np.GetConnectionCost()
        if ($c.NetworkCostType -in 'Fixed', 'Variable' -or $c.Roaming -or $c.ApproachingDataLimit -or $c.OverDataLimit) { return "$($np.ProfileName)" }
    } catch {}
    return $null
}

# Pause: $null = not paused, MaxValue = until resumed, otherwise the time it ends
function Get-PauseUntil {
    if (-not (Test-Path $PauseFlag)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($PauseFlag)
        if ($raw -match 'until=(\S+)') { return [datetime]$Matches[1] }
    } catch {}
    return [datetime]::MaxValue
}
function Set-Pause($until) {
    $text = $(if ($until) { "until=" + ([datetime]$until).ToString("s") } else { "" })
    [System.IO.File]::WriteAllText($PauseFlag, $text)
    Update-All
}

# Upload speed steps for the slider (value = rclone --bwlimit; "" = full speed)
$script:speedSteps = @(
    @{ v = "128k"; t = "128 KB/s";   m = "about 1 Mbit/s";  f = 2 },
    @{ v = "256k"; t = "256 KB/s";   m = "about 2 Mbit/s";  f = 2 },
    @{ v = "512k"; t = "512 KB/s";   m = "about 4 Mbit/s";  f = 2 },
    @{ v = "1M";   t = "1 MB/s";     m = "about 8 Mbit/s";  f = 4 },
    @{ v = "2M";   t = "2 MB/s";     m = "about 17 Mbit/s"; f = 4 },
    @{ v = "5M";   t = "5 MB/s";     m = "about 42 Mbit/s"; f = 8 },
    @{ v = "10M";  t = "10 MB/s";    m = "about 84 Mbit/s"; f = 8 },
    @{ v = "";     t = "Full speed"; m = "no limit";        f = 8 }
)
$script:fullIndex = $script:speedSteps.Count - 1
function Get-SpeedIndex {
    $v = $null
    try { if (Test-Path $SpeedFile) { $v = ([System.IO.File]::ReadAllText($SpeedFile)).Trim() } } catch {}
    if ($null -eq $v -and (Test-Path $SlowFlag)) { $v = "512k" }       # older slow mode switch
    if (-not $v) { return $script:fullIndex }
    for ($i = 0; $i -lt $script:speedSteps.Count; $i++) { if ($script:speedSteps[$i].v -eq $v) { return $i } }
    return $script:fullIndex
}
function Set-SpeedIndex([int]$i) {
    if ($i -ge $script:fullIndex) { Remove-Item $SpeedFile -Force -ErrorAction SilentlyContinue }
    else { [System.IO.File]::WriteAllText($SpeedFile, $script:speedSteps[$i].v) }
    Remove-Item $SlowFlag -Force -ErrorAction SilentlyContinue
}

# Progress and the last uploaded file, read from the end of the run's log (only when it grew)
$script:progCache = @{ file = $null; len = -1; value = $null }
function Get-Progress([string]$log) {
    if (-not $log -or -not (Test-Path -LiteralPath $log)) { return $null }
    try {
        $fs = [System.IO.File]::Open($log, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]"ReadWrite, Delete")
        try {
            $len = $fs.Length
            if ($script:progCache.file -eq $log -and $script:progCache.len -eq $len) { return $script:progCache.value }
            $n = [int][Math]::Min($len, 1MB)
            [void]$fs.Seek(-$n, [System.IO.SeekOrigin]::End)
            $buf = New-Object byte[] $n
            $read = 0
            while ($read -lt $n) { $r = $fs.Read($buf, $read, $n - $read); if ($r -le 0) { break }; $read += $r }
        } finally { $fs.Dispose() }
        $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
        $value = [pscustomobject]@{ hasStats = $false; at = $null; done = $null; total = $null; pct = $null; speed = $null
                                    eta = $null; files = $null; counting = $false; lastFile = $null }
        $ms = [regex]::Matches($text, '(?m)^(\d{4}/\d\d/\d\d \d\d:\d\d:\d\d) (?:INFO|NOTICE)\s*:\s+([\d.]+ \S+) / ([\d.]+ \S+), (?:(\d+)%|-), ([\d.]+ \S+/s), ETA (\S+)(?: \(xfr#(\d+)/(\d+)(?:, chk#(\d+)/(\d+))?\))?')
        if ($ms.Count -gt 0) {
            $g = $ms[$ms.Count - 1].Groups
            $value.hasStats = $true
            $value.at       = [datetime]::ParseExact($g[1].Value, "yyyy/MM/dd HH:mm:ss", $null)
            $value.done     = Format-Size $g[2].Value
            $value.total    = Format-Size $g[3].Value
            $value.pct      = $(if ($g[4].Success) { [int]$g[4].Value } else { $null })
            $value.speed    = $g[5].Value
            $value.eta      = $g[6].Value
            $value.files    = $(if ($g[7].Success) { "{0:N0} of {1:N0} files" -f [int]$g[7].Value, [int]$g[8].Value } else { $null })
            $value.counting = ($g[9].Success -and [int]$g[9].Value -lt [int]$g[10].Value)
        }
        $fm = [regex]::Matches($text, '(?m)^\d{4}/\d\d/\d\d \d\d:\d\d:\d\d (?:INFO|NOTICE)\s*: (.+?): (?:Copied \((?:new|replaced existing)\)|Skipped copy as --dry-run)')
        if ($fm.Count -gt 0) { $value.lastFile = $fm[$fm.Count - 1].Groups[1].Value }
        $script:progCache = @{ file = $log; len = $len; value = $value }
        return $value
    } catch { return $null }
}

$script:nextRunText = "unknown"; $script:nextRunTime = $null
$script:nextRunCheckedAt = [datetime]::MinValue
function Update-NextRun {
    if (((Get-Date) - $script:nextRunCheckedAt).TotalSeconds -lt 60) { return }
    $script:nextRunCheckedAt = Get-Date
    $script:nextRunTime = $null
    try {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        if ($task.State -eq "Disabled") { $script:nextRunText = "schedule disabled" }
        else {
            $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction Stop
            if ($info.NextRunTime) { $script:nextRunTime = $info.NextRunTime; $script:nextRunText = Format-When $info.NextRunTime }
            else { $script:nextRunText = "not scheduled" }
        }
    } catch { $script:nextRunText = "schedule not installed" }
}

# =============================================================================
# Actions
# =============================================================================
function Show-Note([string]$text, [string]$kind = "Info") { $script:tray.ShowBalloonTip(4000, "Home backup", $text, $kind) }

function Start-Backup([switch]$DryRun) {
    if (Test-BackupRunning (Get-State)) { Show-Note "A backup is already running."; return }
    $metered = Test-Metered
    if ($metered) { Show-Note "You're on a metered connection ($metered), so the backup won't run. It will run on a normal connection." "Warning"; return }
    $psArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", "`"$BackupScript`"", "-Force")
    if ($DryRun) { $psArgs += "-DryRun" }
    Start-Process -FilePath "powershell.exe" -ArgumentList $psArgs -WindowStyle Hidden
    $script:startRequestedAt = Get-Date
    Update-All
}
function Stop-Backup {
    $state = Get-State
    if (-not (Test-BackupRunning $state)) { return }
    New-Item -ItemType File -Force -Path $StopFlag | Out-Null
    Get-CimInstance Win32_Process -Filter "Name='rclone.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ParentProcessId -eq $state.pid -or $_.CommandLine -like "*home-backup*" } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}
function Open-LatestLog {
    $state = Get-State
    $log = if ($state -and $state.logFile -and (Test-Path $state.logFile)) { $state.logFile } else {
        Get-ChildItem $StateDir -Filter "home-backup-*.log" -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName
    }
    if (-not $log) { Show-Note "No log files yet."; return }
    $safe = $log.Replace("'", "''")
    # Whole log from the top, then keeps following new lines (like tail -f -n +1)
    $cmd  = "`$host.UI.RawUI.WindowTitle = 'Home backup - live log'; " +
            "try { `$b = `$host.UI.RawUI.BufferSize; `$b.Height = 32766; `$host.UI.RawUI.BufferSize = `$b } catch {}; " +
            "Write-Host 'Live view of $safe' -ForegroundColor Cyan; " +
            "Write-Host 'Read-only. Showing the whole log, then new lines as they come. Close this window to stop watching; the backup keeps running.' -ForegroundColor DarkGray; " +
            "Get-Content -LiteralPath '$safe' -Wait -Encoding UTF8"
    $enc  = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    Start-Process powershell.exe -ArgumentList "-NoExit -NoProfile -EncodedCommand $enc"
}
function Exit-Tray([switch]$Pause) {
    if ($Pause) { [System.IO.File]::WriteAllText($PauseFlag, "") }
    $script:timer.Stop()
    $script:tray.Visible = $false
    $script:tray.Dispose()
    $script:app.Shutdown()
}

# =============================================================================
# The panel (WPF). Built once, then only shown and hidden, so it opens instantly.
# =============================================================================
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Home Backup" Width="424" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ResizeMode="NoResize" ShowInTaskbar="False" Topmost="True" ShowActivated="True"
        FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13" UseLayoutRounding="True"
        TextOptions.TextFormattingMode="Display">
  <Window.Resources>
    <SolidColorBrush x:Key="Bg" Color="#F3F3F3"/>
    <SolidColorBrush x:Key="Card" Color="#FBFBFB"/>
    <SolidColorBrush x:Key="Stroke" Color="#E3E3E3"/>
    <SolidColorBrush x:Key="Fore" Color="#1B1B1B"/>
    <SolidColorBrush x:Key="Dim" Color="#616161"/>
    <SolidColorBrush x:Key="Hover" Color="#0D000000"/>
    <SolidColorBrush x:Key="Accent" Color="#005FB8"/>
    <SolidColorBrush x:Key="AccentFore" Color="#FFFFFF"/>
    <SolidColorBrush x:Key="Track" Color="#D4D4D4"/>

    <Style x:Key="Glyph" TargetType="TextBlock">
      <Setter Property="FontFamily" Value="Segoe Fluent Icons, Segoe MDL2 Assets"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="VerticalAlignment" Value="Center"/>
    </Style>
    <Style x:Key="Small" TargetType="TextBlock">
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Foreground" Value="{DynamicResource Dim}"/>
      <Setter Property="TextTrimming" Value="CharacterEllipsis"/>
    </Style>

    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Foreground" Value="{DynamicResource Fore}"/>
      <Setter Property="Background" Value="{DynamicResource Card}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource Stroke}"/>
      <Setter Property="Padding" Value="12,8"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="5">
              <Grid>
                <Border x:Name="h" Background="{DynamicResource Hover}" CornerRadius="5" Opacity="0"/>
                <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
              </Grid>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="h" Property="Opacity" Value="1"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="b" Property="Opacity" Value="0.8"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Opacity" Value="0.45"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="AccentBtn" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="{DynamicResource Accent}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource Accent}"/>
      <Setter Property="Foreground" Value="{DynamicResource AccentFore}"/>
    </Style>
    <Style x:Key="LinkBtn" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderBrush" Value="Transparent"/>
      <Setter Property="Foreground" Value="{DynamicResource Dim}"/>
      <Setter Property="Padding" Value="7,5"/>
      <Setter Property="FontSize" Value="12"/>
    </Style>
    <Style x:Key="Chip" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Padding" Value="10,4"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Margin" Value="0,0,6,6"/>
    </Style>

    <Style x:Key="Switch" TargetType="ToggleButton">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ToggleButton">
            <Grid Width="40" Height="20" Background="Transparent">
              <Border x:Name="track" CornerRadius="10" BorderThickness="1" BorderBrush="{DynamicResource Dim}" Background="Transparent"/>
              <Ellipse x:Name="thumb" Width="12" Height="12" Fill="{DynamicResource Dim}" HorizontalAlignment="Left" Margin="4,0,0,0"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="track" Property="Background" Value="{DynamicResource Accent}"/>
                <Setter TargetName="track" Property="BorderBrush" Value="{DynamicResource Accent}"/>
                <Setter TargetName="thumb" Property="Fill" Value="{DynamicResource AccentFore}"/>
                <Setter TargetName="thumb" Property="HorizontalAlignment" Value="Right"/>
                <Setter TargetName="thumb" Property="Margin" Value="0,0,4,0"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.4"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="TrackFill" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RepeatButton">
            <Border Height="4" CornerRadius="2" Background="{DynamicResource Accent}"/>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="TrackEmpty" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RepeatButton">
            <Border Background="Transparent"/>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="SliderThumb" TargetType="Thumb">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Thumb">
            <Grid Width="20" Height="20">
              <Ellipse Fill="{DynamicResource Card}" Stroke="{DynamicResource Stroke}" StrokeThickness="1"/>
              <Ellipse x:Name="dot" Width="10" Height="10" Fill="{DynamicResource Accent}"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="dot" Property="Width" Value="12"/><Setter TargetName="dot" Property="Height" Value="12"/></Trigger>
              <Trigger Property="IsDragging" Value="True"><Setter TargetName="dot" Property="Width" Value="8"/><Setter TargetName="dot" Property="Height" Value="8"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="SpeedSlider" TargetType="Slider">
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Slider">
            <Grid Height="24" Background="Transparent">
              <Border Height="4" CornerRadius="2" Background="{DynamicResource Track}" VerticalAlignment="Center" Margin="10,0"/>
              <Track x:Name="PART_Track">
                <Track.DecreaseRepeatButton><RepeatButton Command="Slider.DecreaseLarge" Style="{StaticResource TrackFill}"/></Track.DecreaseRepeatButton>
                <Track.IncreaseRepeatButton><RepeatButton Command="Slider.IncreaseLarge" Style="{StaticResource TrackEmpty}"/></Track.IncreaseRepeatButton>
                <Track.Thumb><Thumb Style="{StaticResource SliderThumb}"/></Track.Thumb>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- slim scrollbar for the panel: shows only when the panel is taller than the screen -->
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="10"/>
      <Setter Property="MinWidth" Value="10"/>
      <Setter Property="Template"><Setter.Value>
        <ControlTemplate TargetType="ScrollBar">
          <Track x:Name="PART_Track" IsDirectionReversed="True">
            <Track.Thumb>
              <Thumb><Thumb.Template><ControlTemplate TargetType="Thumb">
                <Border CornerRadius="3" Background="{DynamicResource Track}" Margin="3,2,1,2"/>
              </ControlTemplate></Thumb.Template></Thumb>
            </Track.Thumb>
          </Track>
        </ControlTemplate>
      </Setter.Value></Setter>
    </Style>
  </Window.Resources>

  <Border x:Name="Root" Margin="12" CornerRadius="8" Background="{DynamicResource Bg}" BorderBrush="{DynamicResource Stroke}" BorderThickness="1">
    <Border.Effect><DropShadowEffect BlurRadius="18" ShadowDepth="3" Opacity="0.25"/></Border.Effect>
    <ScrollViewer x:Name="Scroll" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Focusable="False" PanningMode="VerticalOnly">
    <StackPanel Margin="16,14,16,12">

      <Grid>
        <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <TextBlock Style="{StaticResource Glyph}" Text="&#xE753;" FontSize="20" Foreground="{DynamicResource Accent}" Margin="0,0,10,0"/>
        <StackPanel Grid.Column="1">
          <TextBlock Text="Home Backup" FontSize="15" FontWeight="SemiBold" Foreground="{DynamicResource Fore}"/>
          <TextBlock x:Name="Dest" Style="{StaticResource Small}" Text="OneDrive"/>
        </StackPanel>
        <Button x:Name="BtnClose" Grid.Column="2" Style="{StaticResource LinkBtn}" ToolTip="Close (Esc)" VerticalAlignment="Top">
          <TextBlock Style="{StaticResource Glyph}" Text="&#xE711;" FontSize="11"/>
        </Button>
      </Grid>

      <Border Margin="0,12,0,0" Padding="14" CornerRadius="6" Background="{DynamicResource Card}" BorderBrush="{DynamicResource Stroke}" BorderThickness="1">
        <StackPanel>
          <Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <Grid Width="40" Height="40" Margin="0,0,12,0" VerticalAlignment="Center">
              <Ellipse x:Name="StateDot" Fill="#2EA043"/>
              <TextBlock x:Name="StateGlyph" Style="{StaticResource Glyph}" Text="&#xE73E;" FontSize="18" Foreground="White" HorizontalAlignment="Center" RenderTransformOrigin="0.5,0.5"/>
            </Grid>
            <StackPanel Grid.Column="1" VerticalAlignment="Center">
              <TextBlock x:Name="StatusTitle" Text="Up to date" FontSize="17" FontWeight="SemiBold" Foreground="{DynamicResource Fore}" TextTrimming="CharacterEllipsis"/>
              <TextBlock x:Name="StatusSub" Text="" FontSize="12" Foreground="{DynamicResource Dim}" TextWrapping="Wrap"/>
            </StackPanel>
            <TextBlock x:Name="Pct" Grid.Column="2" Text="" FontSize="26" FontWeight="SemiBold" Foreground="{DynamicResource Fore}" VerticalAlignment="Center" Margin="10,0,0,0"/>
          </Grid>
          <StackPanel x:Name="ProgressPanel" Margin="0,12,0,0" Visibility="Collapsed">
            <ProgressBar x:Name="Bar" Height="6" Minimum="0" Maximum="100" Value="0">
              <ProgressBar.Template>
                <ControlTemplate TargetType="ProgressBar">
                  <Grid>
                    <Border x:Name="PART_Track" CornerRadius="3" Background="{DynamicResource Track}"/>
                    <Border x:Name="PART_Indicator" CornerRadius="3" Background="{DynamicResource Accent}" HorizontalAlignment="Left"/>
                  </Grid>
                </ControlTemplate>
              </ProgressBar.Template>
            </ProgressBar>
            <TextBlock x:Name="ProgLine1" Margin="0,8,0,0" Foreground="{DynamicResource Fore}" TextTrimming="CharacterEllipsis"/>
            <TextBlock x:Name="ProgLine2" Margin="0,2,0,0" Style="{StaticResource Small}"/>
            <StackPanel x:Name="NowRow" Orientation="Horizontal" Margin="0,2,0,0">
              <TextBlock Style="{StaticResource Glyph}" Text="&#xE898;" FontSize="11" Foreground="{DynamicResource Dim}" Margin="0,0,5,0"/>
              <TextBlock x:Name="NowLine" Style="{StaticResource Small}" MaxWidth="330"/>
            </StackPanel>
          </StackPanel>
        </StackPanel>
      </Border>

      <UniformGrid Columns="3" Margin="0,8,0,0">
        <Border Margin="0,0,4,0" Padding="10,8" CornerRadius="6" Background="{DynamicResource Card}" BorderBrush="{DynamicResource Stroke}" BorderThickness="1">
          <StackPanel>
            <TextBlock Style="{StaticResource Small}" Text="Last good backup"/>
            <TextBlock x:Name="T1Val" FontSize="15" FontWeight="SemiBold" Foreground="{DynamicResource Fore}" Margin="0,2,0,0" TextTrimming="CharacterEllipsis"/>
            <TextBlock x:Name="T1Sub" Style="{StaticResource Small}"/>
          </StackPanel>
        </Border>
        <Border Margin="2,0,2,0" Padding="10,8" CornerRadius="6" Background="{DynamicResource Card}" BorderBrush="{DynamicResource Stroke}" BorderThickness="1">
          <StackPanel>
            <TextBlock Style="{StaticResource Small}" Text="Next run"/>
            <TextBlock x:Name="T2Val" FontSize="15" FontWeight="SemiBold" Foreground="{DynamicResource Fore}" Margin="0,2,0,0" TextTrimming="CharacterEllipsis"/>
            <TextBlock x:Name="T2Sub" Style="{StaticResource Small}"/>
          </StackPanel>
        </Border>
        <Border Margin="4,0,0,0" Padding="10,8" CornerRadius="6" Background="{DynamicResource Card}" BorderBrush="{DynamicResource Stroke}" BorderThickness="1">
          <StackPanel>
            <TextBlock Style="{StaticResource Small}" Text="History"/>
            <TextBlock x:Name="T3Val" FontSize="15" FontWeight="SemiBold" Foreground="{DynamicResource Fore}" Margin="0,2,0,0" TextTrimming="CharacterEllipsis"/>
            <TextBlock x:Name="T3Sub" Style="{StaticResource Small}"/>
          </StackPanel>
        </Border>
      </UniformGrid>

      <Grid Margin="0,10,0,0">
        <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="8"/><ColumnDefinition/></Grid.ColumnDefinitions>
        <Button x:Name="BtnRun" Style="{StaticResource AccentBtn}">
          <StackPanel Orientation="Horizontal">
            <TextBlock x:Name="BtnRunGlyph" Style="{StaticResource Glyph}" Text="&#xE768;" Margin="0,0,8,0"/>
            <TextBlock x:Name="BtnRunText" Text="Back up now"/>
          </StackPanel>
        </Button>
        <Button x:Name="BtnTest" Grid.Column="2" Style="{StaticResource Btn}" ToolTip="Lists what would be uploaded; changes nothing in OneDrive">
          <StackPanel Orientation="Horizontal">
            <TextBlock Style="{StaticResource Glyph}" Text="&#xE890;" Margin="0,0,8,0"/>
            <TextBlock Text="Test run"/>
          </StackPanel>
        </Button>
      </Grid>

      <Border Margin="0,10,0,0" CornerRadius="6" Background="{DynamicResource Card}" BorderBrush="{DynamicResource Stroke}" BorderThickness="1">
        <StackPanel>
          <Grid Margin="14,10">
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <TextBlock Style="{StaticResource Glyph}" Text="&#xE823;" Foreground="{DynamicResource Fore}" Margin="0,0,12,0"/>
            <StackPanel Grid.Column="1">
              <TextBlock Text="Scheduled backups" Foreground="{DynamicResource Fore}"/>
              <TextBlock x:Name="SchedSub" Style="{StaticResource Small}"/>
            </StackPanel>
            <ToggleButton x:Name="SwSchedule" Grid.Column="2" Style="{StaticResource Switch}" VerticalAlignment="Center" ToolTip="Turn off to pause scheduled backups"/>
          </Grid>
          <WrapPanel x:Name="ChipsPanel" Margin="40,0,14,4" Visibility="Collapsed">
            <TextBlock Style="{StaticResource Small}" Text="Turn back on:" VerticalAlignment="Center" Margin="0,0,8,6"/>
            <Button x:Name="Chip1h" Style="{StaticResource Chip}" Content="In 1 hour"/>
            <Button x:Name="Chip4h" Style="{StaticResource Chip}" Content="In 4 hours"/>
            <Button x:Name="ChipTomorrow" Style="{StaticResource Chip}" Content="Tomorrow 07:00"/>
            <Button x:Name="ChipForever" Style="{StaticResource Chip}" Content="When I turn it on"/>
          </WrapPanel>
          <Border Height="1" Background="{DynamicResource Stroke}"/>
          <Grid Margin="14,10">
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <TextBlock Style="{StaticResource Glyph}" Text="&#xE893;" Foreground="{DynamicResource Fore}" Margin="0,0,12,0"/>
            <StackPanel Grid.Column="1">
              <TextBlock Text="Skip next run" Foreground="{DynamicResource Fore}"/>
              <TextBlock x:Name="SkipSub" Style="{StaticResource Small}"/>
            </StackPanel>
            <ToggleButton x:Name="SwSkip" Grid.Column="2" Style="{StaticResource Switch}" VerticalAlignment="Center"/>
          </Grid>
          <Border Height="1" Background="{DynamicResource Stroke}"/>
          <StackPanel Margin="14,10,14,12">
            <Grid>
              <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <TextBlock Style="{StaticResource Glyph}" Text="&#xEC4A;" Foreground="{DynamicResource Fore}" Margin="0,0,12,0"/>
              <StackPanel Grid.Column="1">
                <TextBlock Text="Upload speed" Foreground="{DynamicResource Fore}"/>
                <TextBlock Style="{StaticResource Small}" Text="Lower it when your internet is slow"/>
              </StackPanel>
              <TextBlock x:Name="SpeedVal" Grid.Column="2" Text="Full speed" FontWeight="SemiBold" Foreground="{DynamicResource Fore}" VerticalAlignment="Center"/>
            </Grid>
            <Slider x:Name="SpeedSlider" Style="{StaticResource SpeedSlider}" Margin="16,8,0,0" Minimum="0" Maximum="7" Value="7"
                    TickFrequency="1" IsSnapToTickEnabled="True" IsMoveToPointEnabled="True" SmallChange="1" LargeChange="1"/>
            <Grid Margin="26,0,10,0">
              <TextBlock Style="{StaticResource Small}" FontSize="11" Text="128 KB/s" HorizontalAlignment="Left"/>
              <TextBlock Style="{StaticResource Small}" FontSize="11" Text="1 MB/s" HorizontalAlignment="Center"/>
              <TextBlock Style="{StaticResource Small}" FontSize="11" Text="Full" HorizontalAlignment="Right"/>
            </Grid>
            <TextBlock x:Name="SpeedNote" Style="{StaticResource Small}" Margin="26,6,0,0" TextWrapping="Wrap"/>
          </StackPanel>
        </StackPanel>
      </Border>

      <Border Margin="0,10,0,0" CornerRadius="6" Background="{DynamicResource Card}" BorderBrush="{DynamicResource Stroke}" BorderThickness="1">
        <StackPanel>
          <Grid x:Name="KeepHeader" Margin="14,10" Background="Transparent" Cursor="Hand">
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <TextBlock Style="{StaticResource Glyph}" Text="&#xE81C;" Foreground="{DynamicResource Fore}" Margin="0,0,12,0"/>
            <StackPanel Grid.Column="1">
              <TextBlock Text="Keep backups from" Foreground="{DynamicResource Fore}"/>
              <TextBlock x:Name="KeepSub" Style="{StaticResource Small}"/>
            </StackPanel>
            <TextBlock x:Name="KeepChevron" Grid.Column="2" Style="{StaticResource Glyph}" Text="&#xE70D;" FontSize="12" Foreground="{DynamicResource Dim}"/>
          </Grid>
          <StackPanel x:Name="KeepBody" Visibility="Collapsed" Margin="14,0,14,12">
            <TextBlock Style="{StaticResource Small}" FontSize="11" Text="Keep points (what you want)" Margin="0,2,0,0"/>
            <Canvas x:Name="Tl" Height="118" Background="Transparent" Cursor="Cross" Margin="10,0,10,0" ClipToBounds="False" ToolTip="Click the line to add a point, drag a point to move it, click x to remove it"/>
            <TextBlock Style="{StaticResource Small}" FontSize="11" Text="Your backups (what you have)" Margin="0,6,0,2"/>
            <Canvas x:Name="TlReal" Height="46" Background="Transparent" Margin="10,0,10,0" ClipToBounds="False"/>
            <WrapPanel Margin="0,4,0,0">
              <StackPanel Orientation="Horizontal" Margin="0,0,12,2">
                <Ellipse Width="9" Height="9" Fill="#2EA043" Margin="0,0,5,0" VerticalAlignment="Center"/>
                <TextBlock Style="{StaticResource Small}" FontSize="11" Text="complete"/>
              </StackPanel>
              <StackPanel Orientation="Horizontal" Margin="0,0,12,2">
                <Ellipse Width="9" Height="9" Stroke="#E6A000" StrokeThickness="2" Margin="0,0,5,0" VerticalAlignment="Center"/>
                <TextBlock Style="{StaticResource Small}" FontSize="11" Text="stopped part-way (%)"/>
              </StackPanel>
              <StackPanel Orientation="Horizontal" Margin="0,0,0,2">
                <Ellipse Width="9" Height="9" Stroke="#0078D4" StrokeThickness="2" Margin="0,0,5,0" VerticalAlignment="Center"/>
                <TextBlock Style="{StaticResource Small}" FontSize="11" Text="running now (%)"/>
              </StackPanel>
            </WrapPanel>
            <Border Margin="0,6,0,0" Padding="10,7" CornerRadius="5" Background="{DynamicResource Hover}">
              <TextBlock x:Name="TlHover" Style="{StaticResource Small}" TextWrapping="Wrap" TextTrimming="None" Text="Hover a backup for details"/>
            </Border>
            <TextBlock x:Name="KeepHelp" Style="{StaticResource Small}" TextWrapping="Wrap" TextTrimming="None" Margin="0,8,0,0"/>
            <Border Margin="0,8,0,0" Padding="10,8" CornerRadius="5" Background="{DynamicResource Hover}">
              <TextBlock x:Name="KeepStatus" Style="{StaticResource Small}" TextWrapping="Wrap" TextTrimming="None"/>
            </Border>
            <Grid Margin="0,8,0,0">
              <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="8"/><ColumnDefinition/></Grid.ColumnDefinitions>
              <Button x:Name="KeepPreview" Style="{StaticResource Btn}" Content="Preview (test run)" ToolTip="Runs a test run that lists what these points would keep and remove; changes nothing"/>
              <Button x:Name="KeepApply" Grid.Column="2" Style="{StaticResource AccentBtn}" Content="Turn on"/>
            </Grid>
          </StackPanel>
        </StackPanel>
      </Border>

      <Grid Margin="0,8,0,0">
        <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <WrapPanel>
          <Button x:Name="LnkLog" Style="{StaticResource LinkBtn}" ToolTip="Read-only live view of the log (like tail -f)">
            <StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource Glyph}" Text="&#xE8A5;" FontSize="12" Margin="0,0,5,0"/><TextBlock Text="Live log"/></StackPanel>
          </Button>
          <Button x:Name="LnkFolder" Style="{StaticResource LinkBtn}">
            <StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource Glyph}" Text="&#xE8B7;" FontSize="12" Margin="0,0,5,0"/><TextBlock Text="Logs"/></StackPanel>
          </Button>
          <Button x:Name="LnkExcludes" Style="{StaticResource LinkBtn}">
            <StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource Glyph}" Text="&#xE70F;" FontSize="12" Margin="0,0,5,0"/><TextBlock Text="Excluded files"/></StackPanel>
          </Button>
          <Button x:Name="LnkOneDrive" Style="{StaticResource LinkBtn}">
            <StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource Glyph}" Text="&#xE774;" FontSize="12" Margin="0,0,5,0"/><TextBlock Text="OneDrive"/></StackPanel>
          </Button>
        </WrapPanel>
        <Button x:Name="LnkExit" Grid.Column="1" Style="{StaticResource LinkBtn}" VerticalAlignment="Top">
          <StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource Glyph}" Text="&#xE7E8;" FontSize="12" Margin="0,0,5,0"/><TextBlock Text="Exit"/></StackPanel>
        </Button>
      </Grid>

      <Border x:Name="ExitPanel" Visibility="Collapsed" Margin="0,8,0,0" Padding="12" CornerRadius="6" Background="{DynamicResource Card}" BorderBrush="{DynamicResource Stroke}" BorderThickness="1">
        <StackPanel>
          <TextBlock Text="Close the tray icon?" Foreground="{DynamicResource Fore}" FontWeight="SemiBold"/>
          <TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Margin="0,2,0,8" Text="Reopen it any time from Start menu &gt; Home Backup."/>
          <Button x:Name="BtnExitKeep" Style="{StaticResource Btn}" HorizontalAlignment="Stretch" Margin="0,0,0,6" Content="Exit, keep backups running"/>
          <Button x:Name="BtnExitPause" Style="{StaticResource Btn}" HorizontalAlignment="Stretch" Margin="0,0,0,6" Content="Exit and pause backups"/>
          <Button x:Name="BtnExitCancel" Style="{StaticResource LinkBtn}" HorizontalAlignment="Center" Content="Cancel"/>
        </StackPanel>
      </Border>

    </StackPanel>
    </ScrollViewer>
  </Border>
</Window>
'@

$script:app = New-Object System.Windows.Application
$script:app.ShutdownMode = [System.Windows.ShutdownMode]::OnExplicitShutdown

$win = [System.Windows.Markup.XamlReader]::Parse($xaml)
$script:win = $win
$script:ui = @{}
foreach ($n in "Root","Dest","BtnClose","StateDot","StateGlyph","StatusTitle","StatusSub","Pct","ProgressPanel","Bar","ProgLine1","ProgLine2",
               "NowRow","NowLine","T1Val","T1Sub","T2Val","T2Sub","T3Val","T3Sub","BtnRun","BtnRunGlyph","BtnRunText","BtnTest",
               "SwSchedule","SchedSub","ChipsPanel","Chip1h","Chip4h","ChipTomorrow","ChipForever","SwSkip","SkipSub",
               "SpeedSlider","SpeedVal","SpeedNote","LnkLog","LnkFolder","LnkExcludes","LnkOneDrive","LnkExit",
               "ExitPanel","BtnExitPause","BtnExitKeep","BtnExitCancel",
               "KeepHeader","KeepSub","KeepChevron","KeepBody","Tl","TlReal","TlHover","KeepHelp","KeepStatus","KeepPreview","KeepApply") {
    $script:ui[$n] = $win.FindName($n)
}
$ui = $script:ui
$ui.Dest.Text = $DestText
$win.Left = -10000; $win.Top = -10000      # first show happens off-screen, then it is moved into place

# A mistake in a click handler must not close the tray
$script:app.Add_DispatcherUnhandledException({
    param($s, $e)
    Add-Content -Path $ErrorLog -Value "[$(Get-Date -Format s)] $($e.Exception.Message)"
    $e.Handled = $true
})

# Spinning sync icon while backing up
$script:spin = New-Object System.Windows.Media.RotateTransform
$ui.StateGlyph.RenderTransform = $script:spin
$script:spinAnim = New-Object System.Windows.Media.Animation.DoubleAnimation([double]0, [double]360, (New-Object System.Windows.Duration ([TimeSpan]::FromSeconds(1.6))))
$script:spinAnim.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
$script:spinning = $false

# --- Light / dark -----------------------------------------------------------------
function Test-LightTheme {
    try { return ((Get-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize" -Name SystemUsesLightTheme -ErrorAction Stop).SystemUsesLightTheme -eq 1) }
    catch { return $true }
}
function New-Brush([string]$hex) {
    $b = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($hex))
    $b.Freeze(); return $b
}
$script:themeIsLight = $null
function Set-Theme([bool]$light) {
    $p = $(if ($light) {
        @{ Bg = "#F3F3F3"; Card = "#FBFBFB"; Stroke = "#E3E3E3"; Fore = "#1B1B1B"; Dim = "#616161"; Hover = "#0D000000"
           Accent = "#005FB8"; AccentFore = "#FFFFFF"; Track = "#D4D4D4" }
    } else {
        @{ Bg = "#202020"; Card = "#2B2B2B"; Stroke = "#3B3B3B"; Fore = "#FFFFFF"; Dim = "#ABABAB"; Hover = "#17FFFFFF"
           Accent = "#60CDFF"; AccentFore = "#000000"; Track = "#4A4A4A" }
    })
    # The cast unwraps PowerShell's wrapper, so WPF gets a real Brush
    foreach ($k in $p.Keys) { $script:win.Resources[$k] = [System.Windows.Media.Brush](New-Brush $p[$k]) }
    $script:themeIsLight = $light
}

# --- Show / hide -------------------------------------------------------------------
$script:hiddenAt = [datetime]::MinValue
$script:anchor = $null      # where the tray icon was clicked, in WPF units

# Open next to the taskbar (bottom, top, left or right), as close to the tray icon as fits
function Move-Panel {
    $wa = [System.Windows.SystemParameters]::WorkArea
    $sw = [System.Windows.SystemParameters]::PrimaryScreenWidth
    # never taller than the screen: the panel scrolls instead (8 px gap top and bottom)
    $maxH = [double]($wa.Height + 8)
    if ($script:win.MaxHeight -ne $maxH) { $script:win.MaxHeight = $maxH; $script:win.UpdateLayout() }
    $w  = $script:win.ActualWidth; $h = $script:win.ActualHeight
    $edge = $(if ($wa.Left -gt 0) { "left" } elseif ($wa.Top -gt 0) { "top" } elseif ($wa.Right -lt $sw) { "right" } else { "bottom" })
    $ax = $(if ($script:anchor) { $script:anchor.X } else { $wa.Right })
    $ay = $(if ($script:anchor) { $script:anchor.Y } else { $wa.Bottom })
    switch ($edge) {
        "left"   { $x = $wa.Left - 4;          $y = $ay - $h / 2 }
        "right"  { $x = $wa.Right - $w + 4;    $y = $ay - $h / 2 }
        "top"    { $x = $ax - $w / 2;          $y = $wa.Top - 4 }
        default  { $x = $ax - $w / 2;          $y = $wa.Bottom - $h + 4 }
    }
    # 4 = the 12 px shadow margin minus an 8 px gap from the screen edge
    $script:win.Left = [Math]::Max($wa.Left - 4, [Math]::Min($x, $wa.Right - $w + 4))
    $script:win.Top  = [Math]::Max($wa.Top - 4,  [Math]::Min($y, $wa.Bottom - $h + 4))
}
function Show-Panel {
    $ui.ExitPanel.Visibility = "Collapsed"
    $cursor = [System.Windows.Forms.Cursor]::Position
    Update-All -Panel
    $script:win.Show()
    $script:win.UpdateLayout()
    try {
        $m = [System.Windows.PresentationSource]::FromVisual($script:win).CompositionTarget.TransformFromDevice
        $script:anchor = $m.Transform((New-Object System.Windows.Point $cursor.X, $cursor.Y))
    } catch { $script:anchor = $null }
    Move-Panel
    $script:win.Activate() | Out-Null
    $h = (New-Object System.Windows.Interop.WindowInteropHelper $script:win).Handle
    [void][HbWin]::SetForegroundWindow($h)
}
function Hide-Panel {
    if ($script:win.IsVisible) { $script:win.Hide(); $script:hiddenAt = Get-Date }
}
function Switch-Panel {
    if ($script:win.IsVisible) { Hide-Panel; return }
    if (((Get-Date) - $script:hiddenAt).TotalMilliseconds -lt 400) { return }   # this click is what closed it
    Show-Panel
}
$win.Add_Deactivated({ Hide-Panel })
$win.Add_SizeChanged({ if ($script:win.IsVisible) { Move-Panel } })
$win.Add_KeyDown({ param($s, $e) if ($e.Key -eq [System.Windows.Input.Key]::Escape) { Hide-Panel } })

# --- Wire up the controls ---------------------------------------------------------
$ui.BtnClose.Add_Click({ Hide-Panel })
$ui.BtnRun.Add_Click({ if (Test-BackupRunning (Get-State)) { Stop-Backup } else { Start-Backup }; Update-All })
$ui.BtnTest.Add_Click({ Start-Backup -DryRun })
$ui.SwSchedule.Add_Click({
    if ($ui.SwSchedule.IsChecked) { Remove-Item $PauseFlag -Force -ErrorAction SilentlyContinue }
    else { [System.IO.File]::WriteAllText($PauseFlag, "") }
    Update-All
})
$ui.Chip1h.Add_Click({ Set-Pause (Get-Date).AddHours(1) })
$ui.Chip4h.Add_Click({ Set-Pause (Get-Date).AddHours(4) })
$ui.ChipTomorrow.Add_Click({ Set-Pause (Get-Date).Date.AddDays(1).AddHours(7) })
$ui.ChipForever.Add_Click({ Set-Pause $null })
$ui.SwSkip.Add_Click({
    if ($ui.SwSkip.IsChecked) { New-Item -ItemType File -Force -Path $SkipFlag | Out-Null } else { Remove-Item $SkipFlag -Force -ErrorAction SilentlyContinue }
    Update-All
})

# Speed slider: the label follows the slider at once; the setting is saved 0.6 s after you stop moving it,
# so dragging across it doesn't restart a running upload several times
$script:settingSlider = $false
$script:speedTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:speedTimer.Interval = [TimeSpan]::FromMilliseconds(600)
$script:speedTimer.Add_Tick({
    $script:speedTimer.Stop()
    Set-SpeedIndex ([int]$ui.SpeedSlider.Value)
    Update-All
})
function Show-SpeedText([int]$i) {
    $s = $script:speedSteps[$i]
    $ui.SpeedVal.Text = $s.t
    $note = "$($s.m)$($script:dot)$($s.f) files at a time"
    if (Test-BackupRunning (Get-State)) { $note += "$($script:dot)the running backup switches within 15 s" }
    $ui.SpeedNote.Text = $note
}
$ui.SpeedSlider.Add_ValueChanged({
    if ($script:settingSlider) { return }
    Show-SpeedText ([int]$ui.SpeedSlider.Value)
    $script:speedTimer.Stop(); $script:speedTimer.Start()
})

# --- Keep points timeline ------------------------------------------------------------
# Each point = "keep one backup from about this long ago". Saved as {"points":[...],"approved":bool}.
# Any change turns it off again (approved = false) until a test run has shown the plan and you click Turn on.
$script:tlSteps = @((1/24), (3/24), 0.25, 0.5, 0.75, 1, 2, 3, 4, 5, 7, 10, 14, 21, 30, 45, 60, 90)   # 1 hr ... 90 d
$script:tlMaxPoints = 15
$script:tlMax   = 90.0
$script:tlDrag  = -1          # index of the point being dragged, -1 = none
# Short labels: 6 hr, 12 hr, 1 d, 7 d, 90 d
function Format-Age([double]$d) {
    if ($d -lt 1) { return "$([int][Math]::Round($d * 24)) hr" }
    return "$d d"
}
function Get-KeepKey($pts) { return (($pts | ForEach-Object { ([double]$_).ToString([System.Globalization.CultureInfo]::InvariantCulture) }) -join ",") }
function Read-KeepConfig {
    # default points: 12 hr, 3 d, 7 d, 14 d, 30 d, 60 d, 90 d
    $r = @{ exists = $false; points = @([double]0.5, [double]3, [double]7, [double]14, [double]30, [double]60, [double]90); approved = $false; key = "" }
    try {
        if (Test-Path $HistoryFile) {
            $j = [System.IO.File]::ReadAllText($HistoryFile) | ConvertFrom-Json
            $p = @($j.points | ForEach-Object { [double]$_ } | Where-Object { $_ -gt 0 -and $_ -le 3650 } | Sort-Object -Unique)
            if ($p.Count -gt 0) { $r.points = $p; $r.exists = $true; $r.approved = [bool]$j.approved }
        }
    } catch {}
    $r.key = Get-KeepKey $r.points
    return $r
}
function Save-KeepPoints([bool]$approved) {
    $pts = @($script:tlPoints | ForEach-Object { [double]$_ } | Sort-Object -Unique)
    if ($pts.Count -eq 0) { Remove-Item $HistoryFile -Force -ErrorAction SilentlyContinue; return }
    $json = [ordered]@{ points = $pts; approved = $approved } | ConvertTo-Json
    [System.IO.File]::WriteAllText($HistoryFile, $json)
}
# All maths in [double]: with a whole number like 1 next to a fraction, PowerShell can pick the
# whole-number version of Math.Min/Max and round 0.6 to 1, which made points jump to the ends.
function Get-TlWidth { return [Math]::Max([double]60, [double]$ui.Tl.ActualWidth) }
function Get-TlX([double]$d) { return [Math]::Log([double]1 + $d) / [Math]::Log([double]1 + $script:tlMax) * (Get-TlWidth) }
function Get-TlDays([double]$x) {
    [double]$f = $x / (Get-TlWidth)
    if ($f -lt 0) { $f = 0.0 }
    if ($f -gt 1) { $f = 1.0 }
    [double]$d = [Math]::Exp($f * [Math]::Log([double]1 + $script:tlMax)) - 1
    $best = $script:tlSteps[0]
    foreach ($s in $script:tlSteps) { if ([Math]::Abs($s - $d) -lt [Math]::Abs($best - $d)) { $best = $s } }
    return [double]$best
}
function New-TlText([string]$text, [string]$brushKey, [double]$size = 11) {
    $t = New-Object System.Windows.Controls.TextBlock
    $t.Text = $text; $t.FontSize = $size
    $t.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, $brushKey)
    return $t
}
function Draw-Timeline {
    $c = $ui.Tl
    $c.Children.Clear()
    $w = Get-TlWidth
    [double]$ly = 96          # height of the line; labels stack in up to 4 rows above it
    $inf = New-Object System.Windows.Size ([double]::PositiveInfinity), ([double]::PositiveInfinity)
    $line = New-Object System.Windows.Shapes.Rectangle
    $line.Width = $w; $line.Height = 2
    $line.SetResourceReference([System.Windows.Shapes.Shape]::FillProperty, "Track")
    [System.Windows.Controls.Canvas]::SetTop($line, $ly - 1); [void]$c.Children.Add($line)
    $pts = @($script:tlPoints | Sort-Object)
    if ($pts.Count -gt 0) {
        $span = New-Object System.Windows.Shapes.Rectangle
        $span.Width = (Get-TlX $pts[-1]); $span.Height = 4; $span.RadiusX = 2; $span.RadiusY = 2
        $span.SetResourceReference([System.Windows.Shapes.Shape]::FillProperty, "Accent")
        [System.Windows.Controls.Canvas]::SetTop($span, $ly - 2); [void]$c.Children.Add($span)
    }
    $now = New-Object System.Windows.Shapes.Ellipse
    $now.Width = 12; $now.Height = 12; $now.ToolTip = "Latest backup (always kept)"
    $now.SetResourceReference([System.Windows.Shapes.Shape]::FillProperty, "Accent")
    [System.Windows.Controls.Canvas]::SetLeft($now, -6); [System.Windows.Controls.Canvas]::SetTop($now, $ly - 6); [void]$c.Children.Add($now)
    foreach ($tk in @(@(0, "now"), @(1, "1 d"), @(7, "1 wk"), @(30, "1 mo"), @(90, "3 mo"))) {
        $t = New-TlText $tk[1] "Dim"
        $t.Measure($inf)
        $tx = [Math]::Max([double]-6, [Math]::Min([double]((Get-TlX $tk[0]) - $t.DesiredSize.Width / 2), [double]($w - $t.DesiredSize.Width + 6)))
        [System.Windows.Controls.Canvas]::SetLeft($t, $tx); [System.Windows.Controls.Canvas]::SetTop($t, $ly + 10); [void]$c.Children.Add($t)
    }
    # Points from left to right; each label goes in the lowest row where it doesn't overlap the one before
    $rowRight = @([double]::MinValue, [double]::MinValue, [double]::MinValue, [double]::MinValue)
    $order = @(0..($script:tlPoints.Count - 1) | Where-Object { $script:tlPoints.Count -gt 0 } | Sort-Object { [double]$script:tlPoints[$_] })
    foreach ($i in $order) {
        $d = [double]$script:tlPoints[$i]
        $cx = Get-TlX $d
        $lbl = New-Object System.Windows.Controls.Border
        $lbl.Tag = [int]$i; $lbl.Cursor = [System.Windows.Input.Cursors]::SizeWE
        $lbl.CornerRadius = New-Object System.Windows.CornerRadius 4
        $lbl.Padding = New-Object System.Windows.Thickness 5, 0, 3, 1
        $lbl.BorderThickness = New-Object System.Windows.Thickness 1
        $lbl.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "Card")
        $lbl.SetResourceReference([System.Windows.Controls.Border]::BorderBrushProperty, "Accent")
        $row = New-Object System.Windows.Controls.StackPanel
        $row.Orientation = "Horizontal"
        [void]$row.Children.Add((New-TlText (Format-Age $d) "Fore"))
        $xb = New-TlText ([string][char]0x00D7) "Dim" 13
        $xb.Tag = "x$i"; $xb.Margin = New-Object System.Windows.Thickness 4, -2, 0, 0; $xb.Cursor = [System.Windows.Input.Cursors]::Hand; $xb.ToolTip = "Remove this point"
        [void]$row.Children.Add($xb)
        $lbl.Child = $row
        $lbl.Measure($inf)
        [double]$lw = $lbl.DesiredSize.Width; [double]$lh = $lbl.DesiredSize.Height
        [double]$left = [Math]::Max([double]-8, [Math]::Min([double]($cx - $lw / 2), [double]($w - $lw + 8)))
        $r = 3
        for ($k = 0; $k -lt 4; $k++) { if ($left -ge $rowRight[$k] + 3) { $r = $k; break } }
        $rowRight[$r] = $left + $lw
        [double]$top = $ly - 12 - $lh - $r * ($lh + 3)
        $stem = New-Object System.Windows.Shapes.Rectangle
        $stem.Width = 1; $stem.Height = [Math]::Max([double]1, [double](($ly - 7) - ($top + $lh)))
        $stem.SetResourceReference([System.Windows.Shapes.Shape]::FillProperty, "Accent")
        [System.Windows.Controls.Canvas]::SetLeft($stem, $cx - 0.5); [System.Windows.Controls.Canvas]::SetTop($stem, $top + $lh); [void]$c.Children.Add($stem)
        $dotE = New-Object System.Windows.Shapes.Ellipse
        $dotE.Tag = [int]$i; $dotE.Cursor = [System.Windows.Input.Cursors]::SizeWE
        $dotE.Width = 14; $dotE.Height = 14; $dotE.StrokeThickness = 3
        $dotE.SetResourceReference([System.Windows.Shapes.Shape]::FillProperty, "Card")
        $dotE.SetResourceReference([System.Windows.Shapes.Shape]::StrokeProperty, "Accent")
        [System.Windows.Controls.Canvas]::SetLeft($dotE, $cx - 7); [System.Windows.Controls.Canvas]::SetTop($dotE, $ly - 7); [void]$c.Children.Add($dotE)
        [System.Windows.Controls.Canvas]::SetLeft($lbl, $left); [System.Windows.Controls.Canvas]::SetTop($lbl, $top); [void]$c.Children.Add($lbl)
    }
}

# --- Real backups row under the timeline ------------------------------------------
$script:backupsCache = @{ mtime = [datetime]::MinValue; len = -1; items = @() }
$script:lastRealKey = ""
$script:tlHoverDefault = "Hover a backup for details"
function Read-BackupsList {
    if (-not (Test-Path -LiteralPath $BackupsFile)) {
        $script:backupsCache = @{ mtime = [datetime]::MinValue; len = -1; items = @() }
        return @()
    }
    try {
        $fi = Get-Item -LiteralPath $BackupsFile -ErrorAction Stop
        if ($fi.LastWriteTimeUtc -eq $script:backupsCache.mtime -and $fi.Length -eq $script:backupsCache.len) {
            return @($script:backupsCache.items)
        }
        $j = [System.IO.File]::ReadAllText($BackupsFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $items = @($j.backups)
        $script:backupsCache = @{ mtime = $fi.LastWriteTimeUtc; len = $fi.Length; items = $items }
        return @($items)
    } catch {
        return @()
    }
}
function New-ProgressArc([double]$cx, [double]$cy, [double]$r, [int]$pct, [System.Windows.Media.Brush]$brush, [double]$thickness) {
    $p = [Math]::Max(5, [Math]::Min(99, $pct))
    [double]$rad = ($p / 100.0) * 2.0 * [Math]::PI
    [double]$sx = $cx
    [double]$sy = $cy - $r
    [double]$ex = $cx + $r * [Math]::Sin($rad)
    [double]$ey = $cy - $r * [Math]::Cos($rad)
    $fig = New-Object System.Windows.Media.PathFigure
    $fig.StartPoint = New-Object System.Windows.Point $sx, $sy
    $arc = New-Object System.Windows.Media.ArcSegment
    $arc.Point = New-Object System.Windows.Point $ex, $ey
    $arc.Size = New-Object System.Windows.Size $r, $r
    $arc.RotationAngle = 0
    $arc.IsLargeArc = ($p -gt 50)
    $arc.SweepDirection = [System.Windows.Media.SweepDirection]::Clockwise
    $arc.IsStroked = $true
    [void]$fig.Segments.Add($arc)
    $geo = New-Object System.Windows.Media.PathGeometry
    [void]$geo.Figures.Add($fig)
    $path = New-Object System.Windows.Shapes.Path
    $path.Data = $geo
    $path.Stroke = $brush
    $path.StrokeThickness = $thickness
    $path.StrokeStartLineCap = [System.Windows.Media.PenLineCap]::Round
    $path.StrokeEndLineCap = [System.Windows.Media.PenLineCap]::Round
    $path.IsHitTestVisible = $false
    return $path
}
function Draw-RealBackups($state, $prog, [switch]$Force) {
    $saved = @(Read-BackupsList)
    $running = (Test-BackupRunning $state) -and (-not $state.dryRun)
    $runName = $null
    $runPct = $null
    $runDone = ""
    if ($running -and $state.startedAt) {
        try { $runStart = [datetime]$state.startedAt } catch { $runStart = Get-Date }
        $runName = $runStart.ToString("yyyy-MM-dd_HH-mm")
        if ($prog -and $prog.hasStats) {
            if ($null -ne $prog.pct) { $runPct = [int]$prog.pct }
            $runDone = "$($prog.done)/$($prog.total)"
        }
    }
    [double]$w = [Math]::Max([double]60, [double]$ui.TlReal.ActualWidth)
    if ($ui.TlReal.ActualWidth -le 0) { $w = Get-TlWidth }
    $key = "$($script:backupsCache.mtime.Ticks)|$($script:backupsCache.len)|$running|$runPct|$runDone|$((Get-Date).ToString('yyyyMMddHHmm'))|$([int]$w)"
    if (-not $Force -and $key -eq $script:lastRealKey) { return }
    $script:lastRealKey = $key

    $entries = New-Object System.Collections.ArrayList
    $now = Get-Date
    foreach ($b in $saved) {
        if (-not $b -or -not $b.name) { continue }
        $bn = [string]$b.name
        if ($running -and $runName -and $bn -eq $runName) { continue }
        try {
            $bt = [datetime]::ParseExact($bn, "yyyy-MM-dd_HH-mm", $null)
        } catch { continue }
        $age = [Math]::Max([double]0, ($now - $bt).TotalDays)
        [void]$entries.Add([pscustomobject]@{
            name   = $bn
            time   = $bt
            age    = $age
            status = $(if ($b.status) { [string]$b.status } else { "unknown" })
            pct    = $(if ($null -ne $b.pct) { [int]$b.pct } else { $null })
            files  = $(if ($null -ne $b.files) { [int]$b.files } else { $null })
            bytes  = $(if ($null -ne $b.bytes) { [double]$b.bytes } else { $null })
            live   = $null
        })
    }
    $savedCount = $entries.Count
    if ($running -and $runName) {
        [void]$entries.Add([pscustomobject]@{
            name   = $runName
            time   = $runStart
            age    = 0.0
            status = "running"
            pct    = $runPct
            files  = $null
            bytes  = $null
            live   = $prog
        })
    }

    $c = $ui.TlReal
    $c.Children.Clear()
    [double]$by = 12.0
    [double]$r = 7.0
    $inf = New-Object System.Windows.Size ([double]::PositiveInfinity), ([double]::PositiveInfinity)

    $base = New-Object System.Windows.Shapes.Line
    $base.X1 = 0; $base.Y1 = $by; $base.X2 = $w; $base.Y2 = $by
    $base.StrokeThickness = 1
    $base.StrokeDashArray = New-Object System.Windows.Media.DoubleCollection
    [void]$base.StrokeDashArray.Add(3.0); [void]$base.StrokeDashArray.Add(3.0)
    $base.SetResourceReference([System.Windows.Shapes.Shape]::StrokeProperty, "Track")
    [void]$c.Children.Add($base)

    if ($entries.Count -eq 0) {
        $script:tlHoverDefault = "No dated backups yet (markers appear after a backup runs)"
    } elseif ($running) {
        $script:tlHoverDefault = "$savedCount saved + 1 running$($script:dot)hover a marker for details"
    } else {
        $script:tlHoverDefault = "$savedCount backup$(if ($savedCount -ne 1) { 's' }) on OneDrive$($script:dot)hover a marker for details"
    }
    $ui.TlHover.Text = $script:tlHoverDefault
    $ui.TlHover.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "Dim")

    $sorted = @($entries | Sort-Object age)
    $rowLastX = @([double]-1000, [double]-1000, [double]-1000)
    [double]$minGap = 18.0
    $maxRow = 0
    $placed = New-Object System.Collections.ArrayList

    foreach ($item in $sorted) {
        [double]$cx = [Math]::Log([double]1 + [Math]::Min($script:tlMax, $item.age)) / [Math]::Log([double]1 + $script:tlMax) * $w
        $mr = 2
        for ($k = 0; $k -lt 3; $k++) {
            if ($cx - $rowLastX[$k] -ge $minGap) { $mr = $k; break }
        }
        $rowLastX[$mr] = $cx
        if ($mr -gt $maxRow) { $maxRow = $mr }
        [double]$cy = $by + ($mr * 18.0)
        [void]$placed.Add([pscustomobject]@{ item = $item; cx = $cx; cy = $cy; row = $mr })
    }

    # Draw stems behind markers
    foreach ($pl in $placed) {
        if ($pl.row -gt 0) {
            $stem = New-Object System.Windows.Shapes.Line
            $stem.X1 = $pl.cx; $stem.Y1 = $by; $stem.X2 = $pl.cx; $stem.Y2 = $pl.cy - $r
            $stem.StrokeThickness = 1
            $stem.SetResourceReference([System.Windows.Shapes.Shape]::StrokeProperty, "Track")
            [void]$c.Children.Add($stem)
        }
    }

    # Draw markers and hit targets
    foreach ($pl in $placed) {
        $item = $pl.item
        [double]$cx = $pl.cx
        [double]$cy = $pl.cy
        $st = [string]$item.status
        $pct = $item.pct

        if ($st -eq "ok") {
            $dot = New-Object System.Windows.Shapes.Ellipse
            $dot.Width = 2.0 * $r; $dot.Height = 2.0 * $r
            $dot.Fill = [System.Windows.Media.Brush]$script:stateBrushes.ok
            $dot.SetResourceReference([System.Windows.Shapes.Shape]::StrokeProperty, "Card")
            $dot.StrokeThickness = 1.5
            [System.Windows.Controls.Canvas]::SetLeft($dot, $cx - $r)
            [System.Windows.Controls.Canvas]::SetTop($dot, $cy - $r)
            [void]$c.Children.Add($dot)
        } elseif ($st -eq "stopped" -or $st -eq "failed") {
            $col = $(if ($st -eq "failed") { [System.Windows.Media.Brush]$script:stateBrushes.failed } else { [System.Windows.Media.Brush]$script:stateBrushes.warn })
            $ring = New-Object System.Windows.Shapes.Ellipse
            $ring.Width = 2.0 * $r; $ring.Height = 2.0 * $r
            $ring.SetResourceReference([System.Windows.Shapes.Shape]::FillProperty, "Card")
            $ring.SetResourceReference([System.Windows.Shapes.Shape]::StrokeProperty, "Track")
            $ring.StrokeThickness = 2.5
            [System.Windows.Controls.Canvas]::SetLeft($ring, $cx - $r)
            [System.Windows.Controls.Canvas]::SetTop($ring, $cy - $r)
            [void]$c.Children.Add($ring)
            if ($null -ne $pct -and $pct -ge 100) {
                $full = New-Object System.Windows.Shapes.Ellipse
                $full.Width = 2.0 * $r; $full.Height = 2.0 * $r
                $full.Stroke = $col; $full.StrokeThickness = 2.5
                [System.Windows.Controls.Canvas]::SetLeft($full, $cx - $r)
                [System.Windows.Controls.Canvas]::SetTop($full, $cy - $r)
                [void]$c.Children.Add($full)
            } elseif ($null -ne $pct) {
                [void]$c.Children.Add((New-ProgressArc $cx $cy ($r - 1.25) $pct $col 2.5))
            } else {
                $unk = New-Object System.Windows.Shapes.Ellipse
                $unk.Width = 2.0 * $r; $unk.Height = 2.0 * $r
                $unk.Stroke = $col; $unk.StrokeThickness = 2
                $unk.StrokeDashArray = New-Object System.Windows.Media.DoubleCollection
                [void]$unk.StrokeDashArray.Add(2.0); [void]$unk.StrokeDashArray.Add(2.0)
                [System.Windows.Controls.Canvas]::SetLeft($unk, $cx - $r)
                [System.Windows.Controls.Canvas]::SetTop($unk, $cy - $r)
                [void]$c.Children.Add($unk)
            }
        } elseif ($st -eq "running") {
            $ring = New-Object System.Windows.Shapes.Ellipse
            $ring.Width = 2.0 * $r; $ring.Height = 2.0 * $r
            $ring.SetResourceReference([System.Windows.Shapes.Shape]::FillProperty, "Card")
            $ring.SetResourceReference([System.Windows.Shapes.Shape]::StrokeProperty, "Track")
            $ring.StrokeThickness = 2.5
            [System.Windows.Controls.Canvas]::SetLeft($ring, $cx - $r)
            [System.Windows.Controls.Canvas]::SetTop($ring, $cy - $r)
            [void]$c.Children.Add($ring)
            $dispPct = $(if ($null -ne $pct) { $pct } else { 15 })
            [void]$c.Children.Add((New-ProgressArc $cx $cy ($r - 1.25) $dispPct ([System.Windows.Media.Brush]$script:stateBrushes.running) 2.5))
        } else {
            $dot = New-Object System.Windows.Shapes.Ellipse
            $dot.Width = 2.0 * $r; $dot.Height = 2.0 * $r
            $dot.Fill = [System.Windows.Media.Brush]$script:stateBrushes.never
            $dot.SetResourceReference([System.Windows.Shapes.Shape]::StrokeProperty, "Card")
            $dot.StrokeThickness = 1.5
            [System.Windows.Controls.Canvas]::SetLeft($dot, $cx - $r)
            [System.Windows.Controls.Canvas]::SetTop($dot, $cy - $r)
            [void]$c.Children.Add($dot)
        }

        if ($st -eq "running") {
            $detail = "Now (started $(Format-When $item.time))$($script:dot)running$(if ($null -ne $pct) { " ($pct%)" })"
            if ($item.live -and $item.live.hasStats) { $detail += "$($script:dot)$($item.live.done) of $($item.live.total)" }
        } else {
            $parts = New-Object System.Collections.ArrayList
            $tStr = $(if ($item.time.Date -eq $now.Date) { "Today " + $item.time.ToString("HH:mm") } else { $item.time.ToString("MMM d HH:mm") })
            [void]$parts.Add($tStr)
            $sStr = switch ($st) {
                "ok"      { "complete" }
                "stopped" { if ($null -ne $pct) { "stopped at $pct%" } else { "stopped part-way" } }
                "failed"  { if ($null -ne $pct) { "failed at $pct%" } else { "failed" } }
                default   { "on OneDrive" }
            }
            [void]$parts.Add($sStr)
            if ($null -ne $item.files) {
                [void]$parts.Add(("{0:N0} old version$(if ([int]$item.files -ne 1) { 's' })" -f [int]$item.files))
            }
            if ($null -ne $item.bytes) {
                [void]$parts.Add((Format-Bytes ([double]$item.bytes)))
            }
            $detail = $parts -join $script:dot
        }

        $hit = New-Object System.Windows.Shapes.Ellipse
        [double]$hr = $r + 2.0
        $hit.Width = 2.0 * $hr; $hit.Height = 2.0 * $hr
        $hit.Fill = [System.Windows.Media.Brushes]::Transparent
        $hit.Cursor = [System.Windows.Input.Cursors]::Hand
        $hit.Tag = [string]$detail
        $hit.ToolTip = [string]$detail
        $hit.Add_MouseEnter({
            param($s, $e)
            $ui.TlHover.Text = [string]$s.Tag
            $ui.TlHover.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "Fore")
        })
        $hit.Add_MouseLeave({
            param($s, $e)
            $ui.TlHover.Text = $script:tlHoverDefault
            $ui.TlHover.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "Dim")
        })
        [System.Windows.Controls.Canvas]::SetLeft($hit, $cx - $hr)
        [System.Windows.Controls.Canvas]::SetTop($hit, $cy - $hr)
        [void]$c.Children.Add($hit)
    }

    # Short labels below markers (up to 2 rows)
    [double]$lblBaseY = $by + ($maxRow * 18.0) + 11.0
    $lblRight = @([double]::MinValue, [double]::MinValue)
    $usedLblRows = 0
    foreach ($pl in $placed) {
        $item = $pl.item
        $st = [string]$item.status
        $pct = $item.pct
        if ($st -eq "running") {
            $lt = $(if ($null -ne $pct) { "now $pct%" } else { "now" })
        } elseif ($item.time.Date -eq $now.Date) {
            $lt = $item.time.ToString("HH:mm") + $(if ($st -in 'stopped', 'failed' -and $null -ne $pct) { " $pct%" } else { "" })
        } else {
            $lt = $item.time.ToString("MMM d") + $(if ($st -in 'stopped', 'failed' -and $null -ne $pct) { " $pct%" } else { "" })
        }
        $tb = New-TlText $lt "Dim" 11
        $tb.Measure($inf)
        [double]$lw = $tb.DesiredSize.Width
        [double]$left = [Math]::Max([double]-6, [Math]::Min([double]($pl.cx - $lw / 2.0), [double]($w - $lw + 6)))
        $lr = -1
        for ($k = 0; $k -lt 2; $k++) {
            if ($left -ge $lblRight[$k] + 5.0) { $lr = $k; break }
        }
        if ($lr -ge 0) {
            $lblRight[$lr] = $left + $lw
            if ($lr + 1 -gt $usedLblRows) { $usedLblRows = $lr + 1 }
            [System.Windows.Controls.Canvas]::SetLeft($tb, $left)
            [System.Windows.Controls.Canvas]::SetTop($tb, $lblBaseY + $lr * 15.0)
            [void]$c.Children.Add($tb)
        }
    }
    $c.Height = $lblBaseY + ([Math]::Max(1, $usedLblRows) * 15.0) + 2.0
}
function Update-KeepStatus {
    $kc = Read-KeepConfig
    $state = Get-State
    $names = ($kc.points | ForEach-Object { Format-Age $_ }) -join ", "
    $ui.KeepSub.Text = "Latest, $names ago$($script:dot)$(if ($kc.approved) { 'on' } else { 'not on yet' })"
    $ui.KeepHelp.Text = "The latest backup is always kept, plus one from about each point, and one older than $(Format-Age ($kc.points | Select-Object -Last 1)) so you can always go back that far. Each kept backup is a full restore point."
    $planOk = ($state -and $state.historyPlanPoints -eq $kc.key -and $kc.exists)
    $busy = Test-BackupRunning $state
    if ($kc.approved) {
        $ui.KeepStatus.Text = "On. After each successful backup the others are folded in or removed (removed folders go to the OneDrive recycle bin).$(if ($planOk) { " Last plan: $($state.historyPlan)." })"
        $ui.KeepApply.Content = "Turn off"; $ui.KeepApply.IsEnabled = $true
    } elseif ($planOk) {
        $ui.KeepStatus.Text = "Preview from $(Format-When $state.historyPlanAt): this $($state.historyPlan). The full list is in the live log. Not on yet: every backup is kept for $KeepDays days until you turn it on."
        $ui.KeepApply.Content = "Turn on"; $ui.KeepApply.IsEnabled = $true
    } else {
        $ui.KeepStatus.Text = "Not on yet: every backup is kept for $KeepDays days. Click Preview to see what these points would keep and remove. It changes nothing."
        $ui.KeepApply.Content = "Turn on"; $ui.KeepApply.IsEnabled = $false
    }
    $ui.KeepPreview.IsEnabled = -not $busy
}
$script:tlPoints = @((Read-KeepConfig).points)
$ui.KeepHeader.Add_MouseLeftButtonUp({
    if ($ui.KeepBody.Visibility -eq "Visible") { $ui.KeepBody.Visibility = "Collapsed"; $ui.KeepChevron.Text = [string][char]0xE70D }
    else {
        $ui.KeepBody.Visibility = "Visible"; $ui.KeepChevron.Text = [string][char]0xE70E; $script:tlPoints = @((Read-KeepConfig).points); Update-KeepStatus
        $st = Get-State
        $pr = $(if (Test-BackupRunning $st) { Get-Progress $st.logFile } else { $null })
        Draw-RealBackups $st $pr -Force
        # once it has grown, scroll so the opened section is in view
        $script:win.Dispatcher.BeginInvoke([System.Windows.Threading.DispatcherPriority]::Loaded, [action]{ $ui.KeepBody.BringIntoView() }) | Out-Null
    }
})
$ui.Tl.Add_SizeChanged({ if ($ui.Tl.ActualWidth -gt 0 -and $script:tlDrag -lt 0) { Draw-Timeline } })
$ui.TlReal.Add_SizeChanged({
    if ($ui.TlReal.ActualWidth -gt 0) {
        $st = Get-State
        $pr = $(if (Test-BackupRunning $st) { Get-Progress $st.logFile } else { $null })
        Draw-RealBackups $st $pr -Force
    }
})

# The timeline handles all mouse work itself (it keeps the mouse while you drag, so redrawing is safe):
#   press on a point (or within 16 px of it) and drag = move it; press on its x = remove it; press elsewhere = add a point
function Get-PointUnder($e) {
    $el = $e.OriginalSource
    while ($el -and -not ($el -is [System.Windows.FrameworkElement] -and $el.Tag -is [int])) {
        if ($el -is [System.Windows.Media.Visual]) { $el = [System.Windows.Media.VisualTreeHelper]::GetParent($el) } else { $el = $null }
        if ([object]::ReferenceEquals($el, $ui.Tl)) { $el = $null }
    }
    if ($el) { return [int]$el.Tag }
    $x = $e.GetPosition($ui.Tl).X
    $best = -1; $bd = 16.0
    for ($i = 0; $i -lt $script:tlPoints.Count; $i++) {
        $dx = [Math]::Abs((Get-TlX $script:tlPoints[$i]) - $x)
        if ($dx -lt $bd) { $best = $i; $bd = $dx }
    }
    return $best
}
function Stop-TlDrag {
    if ($script:tlDrag -lt 0) { return }
    $script:tlDrag = -1
    if ($ui.Tl.IsMouseCaptured) { $ui.Tl.ReleaseMouseCapture() }
    Save-KeepPoints $false
    $script:tlPoints = @((Read-KeepConfig).points)
    Draw-Timeline; Update-KeepStatus
}
$ui.Tl.Add_MouseLeftButtonDown({
    param($s, $e)
    $src = $e.OriginalSource
    if ($src -is [System.Windows.Controls.TextBlock] -and "$($src.Tag)".StartsWith("x")) {
        $ix = [int]"$($src.Tag)".Substring(1)
        $script:tlPoints = @(for ($k = 0; $k -lt $script:tlPoints.Count; $k++) { if ($k -ne $ix) { $script:tlPoints[$k] } })
        Save-KeepPoints $false; Draw-Timeline; Update-KeepStatus
        $e.Handled = $true; return
    }
    $ix = Get-PointUnder $e
    if ($ix -ge 0) {
        $script:tlDrag = $ix
        [void]$ui.Tl.CaptureMouse()
        $e.Handled = $true; return
    }
    $nd = Get-TlDays ($e.GetPosition($ui.Tl).X)
    if ($script:tlPoints -notcontains $nd -and $script:tlPoints.Count -lt $script:tlMaxPoints) {
        $script:tlPoints = @($script:tlPoints) + $nd
        Save-KeepPoints $false; Draw-Timeline; Update-KeepStatus
    }
    $e.Handled = $true
})
$ui.Tl.Add_MouseMove({
    param($s, $e)
    if ($script:tlDrag -lt 0 -or -not $ui.Tl.IsMouseCaptured) { return }
    $nd = Get-TlDays ([double]$e.GetPosition($ui.Tl).X)
    # never land on another point (they would merge into one and seem to vanish)
    $taken = $false
    for ($k = 0; $k -lt $script:tlPoints.Count; $k++) { if ($k -ne $script:tlDrag -and [double]$script:tlPoints[$k] -eq $nd) { $taken = $true } }
    if (-not $taken -and $nd -ne [double]$script:tlPoints[$script:tlDrag]) {
        $script:tlPoints[$script:tlDrag] = $nd
        Draw-Timeline
        $ui.KeepSub.Text = "Latest, $((@($script:tlPoints | Sort-Object -Unique) | ForEach-Object { Format-Age $_ }) -join ', ') ago"
    }
})
$ui.Tl.Add_MouseLeftButtonUp({ Stop-TlDrag })
$ui.Tl.Add_LostMouseCapture({ Stop-TlDrag })
$ui.KeepPreview.Add_Click({
    if (-not (Test-Path $HistoryFile)) { Save-KeepPoints $false }
    Start-Backup -DryRun
    Update-KeepStatus
})
$ui.KeepApply.Add_Click({
    $kc = Read-KeepConfig
    if ($kc.approved) { Save-KeepPoints $false; Show-Note "Keep points turned off: every backup is kept for $KeepDays days again." }
    else { Save-KeepPoints $true; Show-Note "Keep points turned on. They apply after the next successful backup." }
    Update-KeepStatus
})

$ui.LnkLog.Add_Click({ Hide-Panel; Open-LatestLog })
$ui.LnkFolder.Add_Click({ Hide-Panel; Start-Process explorer.exe -ArgumentList "`"$StateDir`"" })
$ui.LnkExcludes.Add_Click({ Hide-Panel; Start-Process notepad.exe -ArgumentList "`"$ExcludesFile`"" })
$ui.LnkOneDrive.Add_Click({ Hide-Panel; Start-Process $OneDriveUrl })
$ui.LnkExit.Add_Click({ $ui.ExitPanel.Visibility = $(if ($ui.ExitPanel.Visibility -eq "Visible") { "Collapsed" } else { "Visible" }) })
$ui.BtnExitCancel.Add_Click({ $ui.ExitPanel.Visibility = "Collapsed" })
$ui.BtnExitKeep.Add_Click({ Exit-Tray })
$ui.BtnExitPause.Add_Click({ Exit-Tray -Pause })

# =============================================================================
# Tray icon
# =============================================================================
$script:tray = New-Object System.Windows.Forms.NotifyIcon
$script:tray.Icon = $script:icons.never
$script:tray.Text = "Home backup"
$script:tray.Visible = $true
$script:tray.Add_MouseClick({
    param($s, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Switch-Panel }
})
$script:tray.Add_BalloonTipClicked({ Show-Panel })
$rmenu = New-Object System.Windows.Forms.ContextMenuStrip
[void]$rmenu.Items.Add("Open Home Backup", $null, { Show-Panel })
[void]$rmenu.Items.Add("Back up now", $null, { Start-Backup })
[void]$rmenu.Items.Add("Watch live log", $null, { Open-LatestLog })
[void]$rmenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
[void]$rmenu.Items.Add("Exit tray (backups keep running)", $null, { Exit-Tray })
$script:tray.ContextMenuStrip = $rmenu

# =============================================================================
# Refresh: tray icon always; the panel only while it is open
# =============================================================================
$script:lastSeenStatus = $null
$script:stateBrushes = @{
    ok = (New-Brush "#2EA043"); running = (New-Brush "#0078D4"); failed = (New-Brush "#D13438")
    paused = (New-Brush "#808080"); warn = (New-Brush "#E6A000"); never = (New-Brush "#969696")
}
$script:stateGlyphs = @{ ok = [string][char]0xE73E; running = [string][char]0xE895; failed = [string][char]0xE711
                         paused = [string][char]0xE769; warn = [string][char]0xE7BA; never = [string][char]0xE753 }

function Update-All([switch]$Panel) {
    $light = Test-LightTheme
    if ($light -ne $script:themeIsLight) { Set-Theme $light }

    $state   = Get-State
    $running = Test-BackupRunning $state
    $pauseUntil = Get-PauseUntil
    if ($pauseUntil -and $pauseUntil -ne [datetime]::MaxValue -and (Get-Date) -ge $pauseUntil) {
        Remove-Item $PauseFlag -Force -ErrorAction SilentlyContinue
        $pauseUntil = $null
        Show-Note "Pause is over: scheduled backups are back on."
    }
    $paused  = [bool]$pauseUntil
    $skip    = Test-Path $SkipFlag
    $speedIx = Get-SpeedIndex
    $limited = $speedIx -lt $script:fullIndex
    Update-NextRun
    $prog = $(if ($running) { Get-Progress $state.logFile } else { $null })
    $okAge = $null
    if ($state -and $state.lastSuccessAt) { try { $okAge = (Get-Date) - [datetime]$state.lastSuccessAt } catch {} }
    $starting = (-not $running -and $script:startRequestedAt -and ((Get-Date) - $script:startRequestedAt).TotalSeconds -lt 20)
    if ($running) { $script:startRequestedAt = $null }

    # ---- status ----
    $pct = 0; $pctText = ""
    if ($running) {
        if ($prog -and $prog.hasStats -and $null -ne $prog.pct) { $pct = $prog.pct; $pctText = "$pct%" }
        $title = $(if ($state.dryRun) { "Test run" } else { "Backing up" })
        $sub = "Started $(Format-When $state.startedAt)"
        $kind = "running"
    } elseif ($starting) {
        $title = "Starting..."; $sub = "Checking the connection"; $kind = "running"
    } elseif ($state -and $state.status -eq "running") {
        $title = "Last run was interrupted"; $sub = "The next run carries on where it stopped."; $kind = "failed"
    } elseif ($paused) {
        $title = $(if ($pauseUntil -eq [datetime]::MaxValue) { "Paused" } else { "Paused until $(Format-When $pauseUntil)" })
        $sub = "Scheduled backups are off. Back up now still works."; $kind = "paused"
    } elseif ($state -and $state.status -in 'stopped', 'skipped' -and $state.message -like "*metered*") {
        $title = "Waiting for a normal connection"; $sub = "Backups don't run on metered connections (hotspot, capped data)."; $kind = "warn"
    } elseif (-not $state -or -not $state.lastResult) {
        $title = "No backup yet"; $sub = $(if ($state -and $state.message) { $state.message } else { "Click Back up now to start." }); $kind = "never"
    } else {
        switch ($state.lastResult) {
            "ok"      { if ($okAge -and $okAge.TotalHours -gt $StaleHours) { $title = "No backup for $([int][Math]::Floor($okAge.TotalDays)) days"; $sub = "Check the live log, or click Back up now."; $kind = "warn" }
                        else { $title = "Up to date"; $sub = "Last good backup $((Format-Ago $state.lastSuccessAt).ToLower())"; $kind = "ok" } }
            "failed"  { $title = "Backup failed"; $sub = "$($state.lastResultMessage)"; $kind = "failed" }
            "stopped" { $title = "Last backup was stopped"; $sub = "The next run carries on where it stopped."; $kind = "warn" }
            default   { $title = "$($state.lastResult)"; $sub = ""; $kind = "never" }
        }
        if ($skip -and $kind -eq "ok") { $sub += "$($script:dot)next run will be skipped" }
    }
    if ($limited) { $sub += "$($script:dot)speed limited to $($script:speedSteps[$speedIx].t)" }

    # ---- tray icon + tooltip ----
    if ($kind -eq "running") { $script:tray.Icon = Get-RunningIcon $pct } else { $script:tray.Icon = $script:icons[$kind] }
    $tip = $(if ($running) {
        $tp = "Home backup: $(if ($pctText) { $pctText } else { 'starting' })"
        if ($prog -and $prog.hasStats) { $sp = ConvertFrom-RcloneEta $prog.eta; if ($sp) { $tp += ", about $(Format-Span $sp) left" } }
        $tp
    } else { "Home backup: $title" })
    if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 60) + "..." }
    $script:tray.Text = $tip

    # ---- notifications when a run finishes ----
    $cur = if ($state) { "$($state.status)|$($state.finishedAt)" } else { "" }
    if ($script:lastSeenStatus -and $cur -ne $script:lastSeenStatus -and $state -and -not $running) {
        switch ($state.status) {
            "ok" {
                $summary = $state.message
                try {
                    $p = Get-Progress $state.logFile
                    $dur = Format-Span ([datetime]$state.finishedAt - [datetime]$state.startedAt)
                    if ($state.dryRun) { if ($p -and $p.hasStats) { $summary = "Test run finished in ${dur}: would upload $($p.total). Nothing changed." } }
                    else { $summary = "Backup completed in $dur$(if ($p -and $p.hasStats) { ": $(if ($p.files) { "$($p.files), " })$($p.done) uploaded." } else { '.' })" }
                } catch {}
                $script:tray.ShowBalloonTip(6000, "Home backup", $summary, "Info")
            }
            "failed"  { $script:tray.ShowBalloonTip(8000, "Home backup failed", "$($state.message)`nClick to open the panel.", "Error") }
            "stopped" { $script:tray.ShowBalloonTip(5000, "Home backup", "$($state.message). The next run carries on where it stopped.", "Warning") }
            "skipped" { if ($state.message -like "*metered*") { $script:tray.ShowBalloonTip(5000, "Home backup", "$($state.message). It will run on a normal connection.", "Info") } }
        }
    }
    $script:lastSeenStatus = $cur

    if (-not $Panel -and -not $script:win.IsVisible) { return }

    # ---- panel ----
    $ui.StateDot.Fill   = [System.Windows.Media.Brush]$script:stateBrushes[$kind]
    $ui.StateGlyph.Text = $script:stateGlyphs[$kind]
    if (($kind -eq "running") -ne $script:spinning) {
        if ($kind -eq "running") { $script:spin.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $script:spinAnim) }
        else { $script:spin.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $null) }
        $script:spinning = ($kind -eq "running")
    }
    $ui.StatusTitle.Text = $title
    $ui.StatusSub.Text   = $sub
    $ui.Pct.Text         = $pctText

    if ($running) {
        $ui.ProgressPanel.Visibility = "Visible"
        if ($prog -and $prog.hasStats) {
            $ui.Bar.Value = [Math]::Max(0, [Math]::Min(100, [int]$prog.pct))
            $l1 = "$($prog.done) of $($prog.total)"
            if ($prog.files) { $l1 += "$($script:dot)$($prog.files)" }
            if ($prog.counting) { $l1 += "$($script:dot)still counting" }
            $ui.ProgLine1.Text = $l1
            $span = ConvertFrom-RcloneEta $prog.eta
            $l2 = Format-Speed $prog.speed
            if ($span) { $l2 += "$($script:dot)about $(Format-Span $span) left$($script:dot)done ~ $(Format-When ($prog.at + $span))" }
            else { $l2 += "$($script:dot)time left: not known yet" }
            $ui.ProgLine2.Text = $l2
        } else {
            $ui.Bar.Value = 0
            $ui.ProgLine1.Text = "Comparing your files with OneDrive..."
            $ui.ProgLine2.Text = "First numbers within a minute"
        }
        if ($prog -and $prog.lastFile) {
            $ui.NowRow.Visibility = "Visible"
            $ui.NowLine.Text = $prog.lastFile
            $ui.NowLine.ToolTip = $prog.lastFile
        } else { $ui.NowRow.Visibility = "Collapsed" }
    } else {
        $ui.ProgressPanel.Visibility = "Collapsed"
    }

    # tiles
    $ui.T1Val.Text = Format-Ago $state.lastSuccessAt
    $ui.T1Sub.Text = $(if ($state -and $state.lastSuccessAt) { Format-When $state.lastSuccessAt } else { "-" })
    if ($paused) { $ui.T2Val.Text = "Paused"; $ui.T2Sub.Text = $(if ($pauseUntil -ne [datetime]::MaxValue) { "until $(Format-When $pauseUntil)" } else { "until you turn it on" }) }
    elseif ($script:nextRunTime) {
        $ui.T2Val.Text = ([datetime]$script:nextRunTime).ToString("HH:mm")
        $in = $(if ($script:nextRunTime -gt (Get-Date)) { "in $(Format-Span ($script:nextRunTime - (Get-Date)))" } else { "due now" })
        $ui.T2Sub.Text = $(if ($skip) { "will be skipped" } else { $in })
    } else { $ui.T2Val.Text = "-"; $ui.T2Sub.Text = $script:nextRunText }
    if ($state -and $state.history -match '^(\d+) folders?, oldest (\d{4})-(\d\d)-(\d\d)') {
        $ui.T3Val.Text = "$($Matches[1]) folder$(if ($Matches[1] -ne '1') { 's' })"
        $ui.T3Sub.Text = "since " + (Get-Date -Year $Matches[2] -Month $Matches[3] -Day $Matches[4]).ToString("d MMM")
    } else { $ui.T3Val.Text = "None yet"; $ui.T3Sub.Text = "kept $KeepDays days" }

    # keep points (the timeline is only redrawn when you change it)
    if ($script:tlDrag -lt 0) { Update-KeepStatus }
    if ($ui.KeepBody.Visibility -eq "Visible") { Draw-RealBackups $state $prog }

    # buttons
    if ($running) {
        $ui.BtnRunText.Text = "Stop backup"; $ui.BtnRunGlyph.Text = [string][char]0xE71A
        $ui.BtnRun.ToolTip = "Safe: the next run carries on where this one stopped"
    } else {
        $ui.BtnRunText.Text = "Back up now"; $ui.BtnRunGlyph.Text = [string][char]0xE768
        $ui.BtnRun.ToolTip = "Back up now, even if scheduled backups are paused"
    }
    $ui.BtnRun.IsEnabled  = -not $starting
    $ui.BtnTest.IsEnabled = -not $running -and -not $starting

    # switches
    $ui.SwSchedule.IsChecked = -not $paused
    $ui.SchedSub.Text = $(if ($paused) { if ($pauseUntil -eq [datetime]::MaxValue) { "Paused until you turn it back on" } else { "Paused, back on $(Format-When $pauseUntil)" } }
                          else { "Every $IntervalHours hours$($script:dot)next $($script:nextRunText)" })
    $ui.ChipsPanel.Visibility = $(if ($paused) { "Visible" } else { "Collapsed" })
    $ui.SwSkip.IsChecked = $skip
    $ui.SwSkip.IsEnabled = -not $paused
    $ui.SkipSub.Text = $(if ($skip) { "The next scheduled run will be skipped" } else { "Skip just the next scheduled run" })

    # speed slider (not while you're moving it)
    if (-not $script:speedTimer.IsEnabled -and -not $ui.SpeedSlider.IsMouseCaptureWithin) {
        $script:settingSlider = $true
        $ui.SpeedSlider.Value = $speedIx
        $script:settingSlider = $false
        Show-SpeedText $speedIx
    }
}

# Older slow-mode switch becomes a slider setting
if ((Test-Path $SlowFlag) -and -not (Test-Path $SpeedFile)) { [System.IO.File]::WriteAllText($SpeedFile, "512k") }

Set-Theme (Test-LightTheme)

$script:timer = New-Object System.Windows.Threading.DispatcherTimer
$script:timer.Interval = [TimeSpan]::FromSeconds(2)
$script:timer.Add_Tick({ try { Update-All } catch { Add-Content -Path $ErrorLog -Value "[$(Get-Date -Format s)] $($_.Exception.Message)" } })
$script:timer.Start()
try { Update-All } catch {}

[void]$script:app.Run()

} catch {
    Add-Content -Path $ErrorLog -Value "[$(Get-Date -Format s)] Tray failed to start: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
} finally {
    try { $script:tray.Dispose() } catch {}
    $script:trayMutex.ReleaseMutex()
}
