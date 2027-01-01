<#
.SYNOPSIS
    Installs Home Backup: backs up your Windows home folder to OneDrive (or any
    rclone remote) on a timer, keeps a dated history of changed and deleted files,
    and adds a tray icon with a panel to see progress, run now, pause, skip and
    set the speed.

.WHAT IT DOES
    Copies the files in src\ to the install folder, writes settings.json there,
    registers two scheduled tasks for the current user (the backup timer, and the
    tray icon at logon), adds a Start menu shortcut "Home Backup" and starts the
    tray icon. No admin rights needed, no password stored.

    Run it again after changing anything in src\ to install the new version.
    Your excludes.txt in the install folder is kept; settings.json is rewritten
    from the options below.

    What's skipped: on the first install, excludes.txt comes from
    src\excludes.txt if you made one (copy src\excludes.example.txt and edit it;
    git ignores it), otherwise from src\excludes.example.txt.

.BEFORE YOU START (one time)
    1. Install rclone:        winget install Rclone.Rclone
                              (then close and reopen PowerShell)
    2. Connect your OneDrive: rclone config
         n (new remote) -> name: onedrive -> storage: onedrive -> leave client id/secret empty
         -> region: global -> edit advanced config: n -> use web browser: y (sign in)
         -> type of connection: 1 (OneDrive Personal or Business)
         -> drive: pick "OneDrive (business)" or "OneDrive (personal)",
            NOT "PersonalCacheLibrary" -> Drive OK? y -> Keep this remote? y -> q
       Your sign-in stays on your own PC only.
    3. Check it:              rclone lsd onedrive:

.INSTALL
    powershell -ExecutionPolicy Bypass -File .\install-home-backup.ps1

    Options (all optional):
      -RemoteName onedrive              rclone remote name from step 2
      -RemoteFolder windows-home-backup cloud folder for the backup (use a NEW one, or leave out)
      -IntervalHours 6                  how often to run
      -KeepHistoryDays 7                days of dated history to keep (0 = forever)
      -InstallDir "$HOME\scripts\home-backup"
      -RcloneExe "C:\path\to\rclone.exe" only if rclone is not found automatically

    Then click the tray dot > "Test run (change nothing)", watch the log, and when
    happy choose "Run backup now" (or wait for the timer). The first run uploads
    everything, so do it on a normal (not metered) connection; it can take hours.

.UNINSTALL
    powershell -ExecutionPolicy Bypass -File .\install-home-backup.ps1 -Uninstall
    Removes the timer, tray icon and Start menu shortcut. Leaves scripts, logs and
    your cloud backup.

.IMPORTANT
    The backup folder must contain only latest/ and dated history folders. If it
    contains anything else (for example files from another tool), the backup
    refuses to run and changes nothing. Use a folder only this backup uses.
#>

param(
    [string]$RemoteName    = "onedrive",
    [string]$RemoteFolder  = "windows-home-backup",
    [int]$IntervalHours    = 6,
    [int]$KeepHistoryDays  = 7,
    [string]$InstallDir    = "$env:USERPROFILE\scripts\home-backup",
    [string]$RcloneExe     = "",
    [switch]$Uninstall
)

$ErrorActionPreference = "Stop"
$SrcDir     = Join-Path $PSScriptRoot "src"
$BackupTask = "HomeBackup"
$TrayTask   = "HomeBackupTray"
$User       = "$env:USERDOMAIN\$env:USERNAME"
$Utf8NoBom  = New-Object System.Text.UTF8Encoding $false
$ShortcutPath = Join-Path ([Environment]::GetFolderPath("Programs")) "Home Backup.lnk"
$Files = @("home-backup.ps1", "home-backup-tray.ps1", "home-backup.vbs", "home-backup-tray.vbs")

function Write-TextFile([string]$path, [string]$text) {
    # No BOM: a BOM breaks the first line of rclone's excludes file.
    [System.IO.File]::WriteAllText($path, ($text -replace "`r?`n", "`r`n"), $Utf8NoBom)
}

# =============================================================================
# Uninstall
# =============================================================================
if ($Uninstall) {
    foreach ($t in $BackupTask, $TrayTask) {
        if (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $t -Confirm:$false
            Write-Host "Removed scheduled task $t" -ForegroundColor Yellow
        }
    }
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.CommandLine -like "*home-backup-tray.ps1*" } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force; Write-Host "Closed tray icon" -ForegroundColor Yellow }
    if (Test-Path $ShortcutPath) { Remove-Item $ShortcutPath -Force; Write-Host "Removed Start menu shortcut" -ForegroundColor Yellow }
    Write-Host "Uninstalled. Files in $InstallDir and your cloud backup were left untouched."
    return
}

# =============================================================================
# Pre-flight: the src files, rclone and the remote
# =============================================================================
foreach ($f in $Files + "excludes.example.txt") {
    if (-not (Test-Path (Join-Path $SrcDir $f))) {
        Write-Host "Missing src\$f next to this installer. Run it from the repo folder." -ForegroundColor Red
        exit 1
    }
}
$fullInstall = [System.IO.Path]::GetFullPath($InstallDir).TrimEnd('\')
$fullSrc     = [System.IO.Path]::GetFullPath($SrcDir).TrimEnd('\')
if ($fullInstall -ieq $fullSrc -or $fullInstall -ieq $PSScriptRoot.TrimEnd('\')) {
    Write-Host "-InstallDir must be a different folder from this repo." -ForegroundColor Red
    exit 1
}

if (-not $RcloneExe) {
    $cmd = Get-Command rclone.exe -ErrorAction SilentlyContinue
    if ($cmd) { $RcloneExe = $cmd.Source }
}
if (-not $RcloneExe) {
    $candidates = @(
        "$env:LOCALAPPDATA\Microsoft\WinGet\Links\rclone.exe",
        "$env:USERPROFILE\bin\rclone.exe",
        "$env:USERPROFILE\scoop\shims\rclone.exe",
        "C:\ProgramData\chocolatey\bin\rclone.exe",
        "C:\Program Files\rclone\rclone.exe",
        "C:\rclone\rclone.exe"
    )
    $RcloneExe = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $RcloneExe) {
    $found = Get-ChildItem "$env:LOCALAPPDATA\Microsoft\WinGet\Packages" -Recurse -Filter rclone.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { $RcloneExe = $found.FullName }
}
if (-not $RcloneExe -or -not (Test-Path $RcloneExe)) {
    Write-Host "rclone was not found." -ForegroundColor Red
    Write-Host "Install it with:  winget install Rclone.Rclone   (then reopen PowerShell and run this again)"
    Write-Host "Or pass its location:  -RcloneExe 'C:\path\to\rclone.exe'"
    exit 1
}
Write-Host "Using rclone: $RcloneExe" -ForegroundColor Cyan

$remotes = & $RcloneExe listremotes
if ($remotes -notcontains "${RemoteName}:") {
    Write-Host "rclone remote '${RemoteName}:' is not set up." -ForegroundColor Red
    Write-Host "Run:  `"$RcloneExe`" config   (see BEFORE YOU START at the top of this file)"
    if ($remotes) { Write-Host "Remotes you have: $($remotes -join ', ')  - pass one with -RemoteName" }
    exit 1
}

New-Item -ItemType Directory -Force -Path $InstallDir, "$InstallDir\logs" | Out-Null

# =============================================================================
# settings.json  (edit later if you like; the scripts read it on every run)
# =============================================================================
$settings = [ordered]@{
    RcloneExe       = $RcloneExe
    RemoteName      = $RemoteName
    RemoteFolder    = $RemoteFolder
    SourceDir       = $env:USERPROFILE
    ExcludesFile    = "$InstallDir\excludes.txt"
    KeepLogsDays    = 30
    KeepHistoryDays = $KeepHistoryDays
    NetCheckHost    = "graph.microsoft.com"
    Transfers       = 8
    Checkers        = 16
    IntervalHours   = $IntervalHours
    TaskName        = $BackupTask
    WebUrl          = "https://www.office.com/launch/onedrive"
}
Write-TextFile "$InstallDir\settings.json" ($settings | ConvertTo-Json)

# =============================================================================
# Copy the scripts (excludes.txt only if you don't have one yet)
# =============================================================================
foreach ($f in $Files) {
    Copy-Item -LiteralPath (Join-Path $SrcDir $f) -Destination (Join-Path $InstallDir $f) -Force
}
if (-not (Test-Path "$InstallDir\excludes.txt")) {
    $ex = Join-Path $SrcDir "excludes.txt"                       # your own list, if you made one
    if (-not (Test-Path $ex)) { $ex = Join-Path $SrcDir "excludes.example.txt" }
    Copy-Item -LiteralPath $ex -Destination "$InstallDir\excludes.txt"
    Write-Host "Excludes list from src\$(Split-Path $ex -Leaf)" -ForegroundColor Gray
} else {
    Write-Host "Kept your existing excludes.txt" -ForegroundColor Gray
}
Write-Host "Files copied to $InstallDir" -ForegroundColor Green

# =============================================================================
# Timer + tray at logon (current user only, no admin, no password stored)
# =============================================================================
$principal = New-ScheduledTaskPrincipal -UserId $User -LogonType Interactive -RunLevel Limited

if ($IntervalHours -lt 1) { $IntervalHours = 1 }
$now   = Get-Date
$start = $now.Date.AddHours([math]::Ceiling(($now.Hour + 1) / $IntervalHours) * $IntervalHours)
if ($start -le $now) { $start = $start.AddHours($IntervalHours) }
$trigger  = New-ScheduledTaskTrigger -Once -At $start -RepetitionInterval (New-TimeSpan -Hours $IntervalHours)
$action   = New-ScheduledTaskAction -Execute "wscript.exe" -Argument "`"$InstallDir\home-backup.vbs`"" -WorkingDirectory $InstallDir
$settingsSet = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 12)
Register-ScheduledTask -TaskName $BackupTask -Description "Backs up the home folder to ${RemoteName}:${RemoteFolder}/latest every $IntervalHours hours, with dated history (rclone)." `
    -Action $action -Trigger $trigger -Settings $settingsSet -Principal $principal -Force | Out-Null
Write-Host "Timer '$BackupTask': every $IntervalHours hours. First run: $($start.ToString('ddd d MMM HH:mm'))" -ForegroundColor Green

$trayTrigger  = New-ScheduledTaskTrigger -AtLogOn -User $User
$trayAction   = New-ScheduledTaskAction -Execute "wscript.exe" -Argument "`"$InstallDir\home-backup-tray.vbs`"" -WorkingDirectory $InstallDir
$traySettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Seconds 0)
Register-ScheduledTask -TaskName $TrayTask -Description "Tray icon for the home backup (status, run now, pause, skip)." `
    -Action $trayAction -Trigger $trayTrigger -Settings $traySettings -Principal $principal -Force | Out-Null
Write-Host "Tray icon starts at every logon ('$TrayTask')." -ForegroundColor Green

# Start menu shortcut to bring the tray icon back after "Exit tray"
$sc = (New-Object -ComObject WScript.Shell).CreateShortcut($ShortcutPath)
$sc.TargetPath       = "$env:SystemRoot\System32\wscript.exe"
$sc.Arguments        = "`"$InstallDir\home-backup-tray.vbs`""
$sc.WorkingDirectory = $InstallDir
$sc.Description      = "Show the home backup tray icon (status, run now, pause, skip)"
$sc.Save()
Write-Host "Start menu shortcut: 'Home Backup' (press Windows, type home backup, Enter)." -ForegroundColor Green

Start-Process wscript.exe -ArgumentList "`"$InstallDir\home-backup-tray.vbs`""
Write-Host ""
Write-Host "Done. Look for a dot in the notification area (click ^ if hidden)." -ForegroundColor Cyan
Write-Host "Next: click it > 'Test run (change nothing)', watch the log, then 'Run backup now'"
Write-Host "on a normal (not metered) connection, or wait for the timer."
Write-Host "Backing up: $env:USERPROFILE  ->  ${RemoteName}:${RemoteFolder}/latest  (history kept $KeepHistoryDays days)"
Write-Host "Edit what's skipped: $InstallDir\excludes.txt"
