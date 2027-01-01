<#
.SYNOPSIS
    Backs up your Windows home folder to OneDrive with rclone, keeping a dated
    history of every file that was changed or deleted.

.DESCRIPTION
    Layout on OneDrive:
        <RemoteFolder>/
            latest/               <- always a full copy of your home folder
            2026-12-30_18-00/     <- old versions of files changed or deleted in that run
            2026-12-30_12-00/
            ...

    Each run syncs your home folder to latest/. Before a file in latest/ is
    replaced or deleted, its old version is MOVED (inside OneDrive, instantly)
    into a folder named after the run. Nothing is ever overwritten or lost:
      - to get back an older version of a file, look in the dated folders
      - history folders older than $KeepHistoryDays days are removed
        (into the OneDrive recycle bin) after a successful run
    Also:
      - Never runs on a metered connection, and stops a run within 15 seconds
        of switching to one.
      - Upload speed slider in the tray (128 KB/s to full speed): fewer files at
        a time and a speed limit, so the backup doesn't use up a slow connection.
      - Only one copy runs at a time.
      - Honors the tray app's Pause and Skip-next-run switches (unless -Force).
      - Writes a status file for the tray app, a log per run, and deletes logs
        older than 30 days.

    Scheduled run:   wscript.exe home-backup.vbs            (on a timer, via Task Scheduler)
    Run now:         powershell -ExecutionPolicy Bypass -File home-backup.ps1 -Force
    Test run:        powershell -ExecutionPolicy Bypass -File home-backup.ps1 -Force -DryRun
#>

param(
    [switch]$DryRun,   # show what would change; change nothing
    [switch]$Force     # run even if paused or "skip next run" is set (used by "Run now")
)

# ---------------------------- SETTINGS ---------------------------------------
# Read from settings.json next to this script (written by the installer; edit it if you like)
$cfg             = Get-Content (Join-Path $PSScriptRoot "settings.json") -Raw | ConvertFrom-Json
$RcloneExe       = $cfg.RcloneExe
$RemoteName      = $cfg.RemoteName
$RemoteFolder    = $cfg.RemoteFolder                   # contains latest/ and the dated history folders
$SourceDir       = $cfg.SourceDir
$ExcludesFile    = $cfg.ExcludesFile
$StateDir        = Join-Path $PSScriptRoot "logs"
$KeepLogsDays    = [int]$cfg.KeepLogsDays
$KeepHistoryDays = [int]$cfg.KeepHistoryDays          # 0 = keep history forever
$NetCheckHost    = $cfg.NetCheckHost
$Transfers       = [int]$cfg.Transfers
$Checkers        = [int]$cfg.Checkers
# Upload speed limit: set with the slider in the tray (saved in logs\home-backup.speed,
# e.g. "512k" or "2M"; no file = full speed). A running backup switches within 15 seconds.
$SlowBwLimit     = "512k"                              # used only if the older "slow internet mode" switch is on
# -----------------------------------------------------------------------------

$ErrorActionPreference = "Stop"
$ts         = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
$LogFile    = Join-Path $StateDir "home-backup-$ts.log"
$StateFile  = Join-Path $StateDir "home-backup.state.json"
$PauseFlag  = Join-Path $StateDir "home-backup.paused"
$SkipFlag   = Join-Path $StateDir "home-backup.skip-next"
$StopFlag   = Join-Path $StateDir "home-backup.stop"
$SlowFlag   = Join-Path $StateDir "home-backup.slow"     # older on/off switch, still honoured
$SpeedFile  = Join-Path $StateDir "home-backup.speed"
$HistoryFile = Join-Path $StateDir "home-backup.history.json"   # keep points from the tray timeline
$BackupsFile = Join-Path $StateDir "home-backup.backups.json"   # real backups on OneDrive for the tray timeline
$Root      = "${RemoteName}:${RemoteFolder}"
$Dest       = "$Root/latest"
$DateFormat = "yyyy-MM-dd_HH-mm"
$RunFolder  = (Get-Date).ToString($DateFormat)         # this run's history folder
$DatedRegex = '^\d{4}-\d{2}-\d{2}_\d{2}-\d{2}$'

New-Item -ItemType Directory -Force -Path $StateDir | Out-Null

function Write-Log([string]$msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
    Write-Host $line
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
}

function Get-State {
    try { if (Test-Path $StateFile) { return (Get-Content $StateFile -Raw | ConvertFrom-Json) } } catch {}
    return $null
}

# Merge fields into the status file the tray app reads
function Set-State([hashtable]$fields) {
    $old = Get-State
    $s = [ordered]@{
        status            = "never"     # running | ok | failed | stopped | skipped | never
        message           = ""
        pid               = $null
        dryRun            = $false
        startedAt         = $null
        finishedAt        = $null
        logFile           = $null
        lastResult        = $null       # ok | failed | stopped  (last real run)
        lastResultAt      = $null
        lastResultMessage = $null
        lastSuccessAt     = $null
        history           = ""          # e.g. "5 folders, oldest 2026-12-29_19-10"
    }
    if ($old) { foreach ($p in $old.PSObject.Properties) { if ($p.Name -ne "snapshots") { $s[$p.Name] = $p.Value } } }
    foreach ($k in $fields.Keys) { $s[$k] = $fields[$k] }
    $tmp = "$StateFile.tmp"
    ($s | ConvertTo-Json) | Set-Content -Path $tmp -Encoding UTF8
    Move-Item -Path $tmp -Destination $StateFile -Force
}

function Now { (Get-Date).ToString("s") }

# Returns a description like "iPhone (Fixed)" when the current internet connection
# is metered (phone hotspot, capped data, roaming); otherwise $null.
function Test-Metered {
    try {
        [void][Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType = WindowsRuntime]
        $np = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
        if (-not $np) { return $null }
        $c = $np.GetConnectionCost()
        if ($c.NetworkCostType -in 'Fixed', 'Variable' -or $c.Roaming -or $c.ApproachingDataLimit -or $c.OverDataLimit) {
            return "$($np.ProfileName) ($($c.NetworkCostType))"
        }
    } catch {}
    return $null
}

# Current upload speed limit: "" = full speed, else an rclone --bwlimit value like "512k" or "2M"
function Get-SpeedLimit {
    try {
        if (Test-Path $SpeedFile) {
            $v = ([System.IO.File]::ReadAllText($SpeedFile)).Trim()
            if ($v -match '^\d+(\.\d+)?[kKmMgG]?$') { return $v }
        }
    } catch {}
    if (Test-Path $SlowFlag) { return $SlowBwLimit }
    return ""
}
function ConvertTo-LimitBytes([string]$v) {
    if ($v -notmatch '^(\d+(?:\.\d+)?)([kKmMgG]?)$') { return 0 }
    $n = [double]$Matches[1]
    switch ($Matches[2].ToLower()) { 'k' { $n *= 1KB } 'm' { $n *= 1MB } 'g' { $n *= 1GB } }
    return $n
}

# Quote one command-line argument for Start-Process
function ConvertTo-Arg([string]$a) {
    if ($a -match '[\s"]') { return '"' + ($a -replace '"', '\"') + '"' }
    return $a
}

# Lists what is directly inside $Root (folders end with "/").
# Returns $null if the listing failed, an empty array if $Root does not exist yet.
function Get-RootListing {
    $ErrorActionPreference = "Continue"   # Windows PowerShell would otherwise stop on rclone's stderr text
    $out = & $RcloneExe lsf $Root --max-depth 1 2>$null
    if ($LASTEXITCODE -eq 3) { return ,@() }     # 3 = directory not found (first run)
    if ($LASTEXITCODE -ne 0) { return $null }
    return ,@($out)
}

# Safety: the ONLY way this script deletes anything itself. Refuses any name that
# is not exactly a dated history folder (or a leftover _incomplete_ temp folder
# from the earlier snapshot version of this script).
function Remove-HistoryFolder([string]$name, [string]$why) {
    if ($name -notmatch '^(_incomplete_)?\d{4}-\d{2}-\d{2}_\d{2}-\d{2}$') {
        throw "Refusing to delete '$name': not a history folder"
    }
    Write-Log "History: removing $name ($why)"
    if ($DryRun) { Write-Log "  (test run: skipped)"; return $true }
    $ErrorActionPreference = "Continue"
    & $RcloneExe purge "$Root/$name" --log-file $LogFile --log-level INFO | Out-Null
    if ($LASTEXITCODE -eq 3) { Write-Log "  (already gone)"; return $true }   # 3 = not found
    if ($LASTEXITCODE -ne 0) { Write-Log "  WARNING: rclone exited with code $LASTEXITCODE"; return $false }
    return $true
}

# ---------------------------------------------------------------------------
# Keep points (set on the timeline in the tray panel; saved in $HistoryFile)
#
# Each history folder T holds the versions files had just BEFORE run T changed
# them. Your home folder as it was at time T = for each file, its copy in the
# first folder from T onwards that has it, else its copy in latest/.
#
# Points split the past into windows: [now, p1), [p1, p2), ... In each window the
# OLDEST folder is kept, plus the NEWEST folder older than the last point (so you
# can always go back at least that far). Every other folder is either:
#   - merged into the nearest older kept folder: its files that the kept folder
#     doesn't already have are MOVED there (inside OneDrive, instant), then the
#     rest (newer versions nobody needs to restore a kept point) is removed; or
#   - removed, if no kept folder is older (nothing kept needs it).
# This keeps every kept folder a full restore point. Nothing is changed unless
# the points are turned on in the panel after a test run showed the plan.
# ---------------------------------------------------------------------------
function Format-Age([double]$d) {
    if ($d -lt 1) { return "$([int][Math]::Round($d * 24)) hours" }
    if ($d -eq 1) { return "1 day" }
    return "$d days"
}
function Get-HistoryConfig {
    if (-not (Test-Path $HistoryFile)) { return $null }
    try {
        $j = [System.IO.File]::ReadAllText($HistoryFile) | ConvertFrom-Json
        $pts = @($j.points | ForEach-Object { [double]$_ } | Where-Object { $_ -gt 0 -and $_ -le 3650 } | Sort-Object -Unique)
        if ($pts.Count -eq 0) { return $null }
        $key = ($pts | ForEach-Object { $_.ToString([System.Globalization.CultureInfo]::InvariantCulture) }) -join ","
        return @{ points = $pts; approved = [bool]$j.approved; key = $key }
    } catch {
        Write-Log "WARNING: could not read $HistoryFile; using the $KeepHistoryDays-day rule"
        return $null
    }
}
function Get-KeepPlan([string[]]$listing, [double[]]$points) {
    $now = Get-Date
    $folders = @($listing | ForEach-Object { $_.TrimEnd('/') } | Where-Object { $_ -match $DatedRegex } | ForEach-Object {
        $t = [datetime]::ParseExact($_, $DateFormat, $null)
        [pscustomobject]@{ name = $_; time = $t; age = ($now - $t).TotalDays }
    } | Sort-Object time)                                   # oldest first
    $keep = [ordered]@{}
    $edges = @([double]0) + $points
    for ($i = 0; $i -lt $points.Count; $i++) {
        $lo = $edges[$i]; $hi = $edges[$i + 1]
        $in = @($folders | Where-Object { $_.age -ge $lo -and $_.age -lt $hi })
        if ($in.Count -gt 0) { $keep[$in[0].name] = "about $(Format-Age $hi) ago" }
    }
    $over = @($folders | Where-Object { $_.age -ge $points[-1] })
    if ($over.Count -gt 0) { $keep[$over[-1].name] = "more than $(Format-Age $points[-1]) ago" }

    $actions = New-Object System.Collections.ArrayList
    $kept = @($folders | Where-Object { $keep.Contains($_.name) })
    foreach ($f in $folders) {
        if ($keep.Contains($f.name)) { continue }
        $older = @($kept | Where-Object { $_.time -lt $f.time })
        if ($older.Count -gt 0) { [void]$actions.Add([pscustomobject]@{ type = "merge"; from = $f.name; into = $older[-1].name }) }
        else { [void]$actions.Add([pscustomobject]@{ type = "remove"; from = $f.name; into = $null }) }
    }
    $nm = @($actions | Where-Object { $_.type -eq "merge" }).Count
    $nr = @($actions | Where-Object { $_.type -eq "remove" }).Count
    $summary = "keeps $($keep.Count) backup$(if ($keep.Count -ne 1) { 's' }), folds $nm into them, removes $nr"
    return [pscustomobject]@{ keep = $keep; actions = $actions; summary = $summary }
}
function Write-KeepPlan($plan) {
    Write-Log "History plan: $($plan.summary)"
    foreach ($k in $plan.keep.Keys) { Write-Log "  keep   $k  ($($plan.keep[$k]))" }
    foreach ($a in $plan.actions) {
        if ($a.type -eq "merge") { Write-Log "  merge  $($a.from) into $($a.into)" }
        else { Write-Log "  remove $($a.from)  (older than every kept backup)" }
    }
}
# Carries out the plan. Stops at the first problem, so nothing is removed after a failed move.
function Invoke-KeepPlan($plan) {
    foreach ($a in @($plan.actions | Where-Object { $_.type -eq "merge" })) {
        if ($a.from -notmatch $DatedRegex -or $a.into -notmatch $DatedRegex) { throw "Refusing to merge '$($a.from)' into '$($a.into)'" }
        Write-Log "History: merging $($a.from) into $($a.into) (moving the versions $($a.into) doesn't have)"
        $ErrorActionPreference = "Continue"
        & $RcloneExe move "$Root/$($a.from)" "$Root/$($a.into)" --ignore-existing --log-file $LogFile --log-level INFO | Out-Null
        if ($LASTEXITCODE -ne 0) { return "merging $($a.from) failed (rclone code $LASTEXITCODE); stopped, nothing more removed" }
        if (-not (Remove-HistoryFolder $a.from "merged into $($a.into)")) { return "could not remove $($a.from) after merging; stopped" }
    }
    foreach ($a in @($plan.actions | Where-Object { $_.type -eq "remove" })) {
        if (-not (Remove-HistoryFolder $a.from "older than every kept backup")) { return "could not remove $($a.from); stopped" }
    }
    return $null
}

# Removes history folders older than $KeepHistoryDays. Returns a warning or $null.
function Remove-OldHistory([string[]]$listing) {
    $warn = $null
    $dirs = @($listing | Where-Object { $_.EndsWith('/') } | ForEach-Object { $_.TrimEnd('/') })
    foreach ($d in ($dirs | Where-Object { $_ -match '^_incomplete_' })) {
        if (-not (Remove-HistoryFolder $d "unfinished copy from an earlier version")) { $warn = "could not remove $d" }
    }
    if ($KeepHistoryDays -le 0) { return $warn }
    $cutoff = (Get-Date).AddDays(-$KeepHistoryDays)
    foreach ($d in ($dirs | Where-Object { $_ -match $DatedRegex })) {
        $t = [datetime]::ParseExact($d, $DateFormat, $null)
        if ($t -lt $cutoff) {
            if (-not (Remove-HistoryFolder $d "older than $KeepHistoryDays days")) { $warn = "could not remove $d" }
        }
    }
    return $warn
}

function Get-HistorySummary([string[]]$listing) {
    $dated = @($listing | ForEach-Object { $_.TrimEnd('/') } | Where-Object { $_ -match $DatedRegex } | Sort-Object)
    if ($dated.Count -eq 0) { return "none yet" }
    return "$($dated.Count) folder$(if ($dated.Count -ne 1) { 's' }), oldest $($dated[0])"
}

# ---------------------------------------------------------------------------
# Cached list of dated backup folders on OneDrive (for the tray timeline)
# The tray only reads $BackupsFile and never contacts OneDrive itself.
# ---------------------------------------------------------------------------
function Get-LastLogPct([string]$logPath) {
    if (-not $logPath -or -not (Test-Path -LiteralPath $logPath)) { return $null }
    try {
        $fs = [System.IO.File]::Open($logPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]"ReadWrite, Delete")
        try {
            $len = $fs.Length
            $n = [int][Math]::Min($len, 1MB)
            [void]$fs.Seek(-$n, [System.IO.SeekOrigin]::End)
            $buf = New-Object byte[] $n
            $read = 0
            while ($read -lt $n) { $r = $fs.Read($buf, $read, $n - $read); if ($r -le 0) { break }; $read += $r }
        } finally { $fs.Dispose() }
        $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
        $ms = [regex]::Matches($text, '(?m)^\d{4}/\d\d/\d\d \d\d:\d\d:\d\d (?:INFO|NOTICE)\s*:\s+[\d.]+ \S+ / [\d.]+ \S+, (?:(\d+)%|-),')
        if ($ms.Count -gt 0 -and $ms[$ms.Count - 1].Groups[1].Success) {
            return [int]$ms[$ms.Count - 1].Groups[1].Value
        }
    } catch {}
    return $null
}
function Get-LogMovedCount([string]$logPath) {
    if (-not $logPath -or -not (Test-Path -LiteralPath $logPath)) { return 0 }
    $count = 0
    try {
        $fs = [System.IO.File]::Open($logPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]"ReadWrite, Delete")
        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
        try {
            while ($null -ne ($line = $sr.ReadLine())) {
                if ($line.EndsWith(": Moved (server-side)")) { $count++ }
            }
        } finally {
            $sr.Dispose()
            $fs.Dispose()
        }
    } catch {}
    return [int]$count
}
function Get-FolderSize([string]$name) {
    if ($name -notmatch $DatedRegex) { return $null }
    $ErrorActionPreference = "Continue"
    $out = & $RcloneExe size "$Root/$name" --json 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    try {
        $j = ($out -join "") | ConvertFrom-Json
        return @{ files = [int]$j.count; bytes = [int64]$j.bytes }
    } catch { return $null }
}
function Read-BackupsFile {
    $map = @{}
    if (-not (Test-Path -LiteralPath $BackupsFile)) { return $map }
    try {
        $j = [System.IO.File]::ReadAllText($BackupsFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        foreach ($b in @($j.backups)) {
            if ($b -and $b.name -and ([string]$b.name -match $DatedRegex)) {
                $n = [string]$b.name
                $map[$n] = @{
                    name   = $n
                    status = $(if ($b.status) { [string]$b.status } else { "unknown" })
                    pct    = $(if ($null -ne $b.pct) { [int]$b.pct } else { $null })
                    files  = $(if ($null -ne $b.files) { [int]$b.files } else { $null })
                    bytes  = $(if ($null -ne $b.bytes) { [int64]$b.bytes } else { $null })
                }
            }
        }
    } catch { return @{} }
    return $map
}
function Save-BackupsList([string[]]$listing, [hashtable]$runUpdate, [string[]]$rescanNames, [switch]$FetchMissingSizes) {
    $map = Read-BackupsFile
    if ($null -ne $listing) {
        $dated = @($listing | ForEach-Object { $_.TrimEnd('/') } | Where-Object { $_ -match $DatedRegex } | Sort-Object -Unique)
        $next = @{}
        foreach ($d in $dated) {
            if ($map.ContainsKey($d)) { $next[$d] = $map[$d] }
            else { $next[$d] = @{ name = $d; status = "unknown"; pct = $null; files = $null; bytes = $null } }
        }
        $map = $next
    }
    if ($runUpdate) {
        $rn = [string]$runUpdate.name
        if ($null -ne $listing) {
            if ($map.ContainsKey($rn)) {
                $map[$rn].status = [string]$runUpdate.status
                $map[$rn].pct    = $runUpdate.pct
            }
        } elseif ($runUpdate.moved -gt 0 -or $map.ContainsKey($rn)) {
            if (-not $map.ContainsKey($rn)) {
                $map[$rn] = @{ name = $rn; status = "unknown"; pct = $null; files = $null; bytes = $null }
            }
            $map[$rn].status = [string]$runUpdate.status
            $map[$rn].pct    = $runUpdate.pct
            if ($runUpdate.moved -gt 0 -and $null -eq $map[$rn].files) {
                $map[$rn].files = [int]$runUpdate.moved
            }
        }
    }
    if ($null -ne $listing) {
        $toSize = New-Object System.Collections.Generic.List[string]
        foreach ($n in @($rescanNames)) {
            if ($n -and $map.ContainsKey($n) -and -not $toSize.Contains($n)) { [void]$toSize.Add($n) }
        }
        if ($FetchMissingSizes) {
            $missing = 0
            foreach ($k in @($map.Keys | Sort-Object -Descending)) {
                if ($null -eq $map[$k].bytes -and -not $toSize.Contains($k)) {
                    [void]$toSize.Add($k)
                    $missing++
                    if ($missing -ge 3) { break }
                }
            }
        }
        foreach ($n in $toSize) {
            $sz = Get-FolderSize $n
            if ($sz) {
                $map[$n].files = $sz.files
                $map[$n].bytes = $sz.bytes
            }
        }
    }
    $arr = New-Object System.Collections.ArrayList
    foreach ($k in @($map.Keys | Sort-Object)) {
        $e = $map[$k]
        [void]$arr.Add([ordered]@{
            name   = $e.name
            status = $e.status
            pct    = $e.pct
            files  = $e.files
            bytes  = $e.bytes
        })
    }
    $out = [ordered]@{ updatedAt = (Now); backups = @($arr.ToArray()) }
    $tmp = "$BackupsFile.tmp"
    ($out | ConvertTo-Json -Depth 4) | Set-Content -Path $tmp -Encoding UTF8
    Move-Item -Path $tmp -Destination $BackupsFile -Force
}

# --- Only one run at a time ---------------------------------------------------
$mutex = New-Object System.Threading.Mutex($false, "Local\home-backup-rclone")
if (-not $mutex.WaitOne(0)) {
    Write-Host "Another backup run is already in progress."
    exit 0
}

$code = 1
try {
    # --- Pause / skip (scheduled runs only) -----------------------------------
    # A timed pause ("until=<time>" in the pause file, set from the tray) ends by itself
    if (Test-Path $PauseFlag) {
        try {
            $raw = [System.IO.File]::ReadAllText($PauseFlag)
            if ($raw -match 'until=(\S+)' -and (Get-Date) -ge [datetime]$Matches[1]) {
                Remove-Item $PauseFlag -Force -ErrorAction SilentlyContinue
            }
        } catch {}
    }
    if (-not $Force) {
        if (Test-Path $PauseFlag) {
            Set-State @{ status = "skipped"; message = "Skipped: backups are paused"; finishedAt = (Now); pid = $null }
            $code = 0; return
        }
        if (Test-Path $SkipFlag) {
            Remove-Item $SkipFlag -Force -ErrorAction SilentlyContinue
            Set-State @{ status = "skipped"; message = "Skipped this run (Skip next run)"; finishedAt = (Now); pid = $null }
            $code = 0; return
        }
    }

    Remove-Item $StopFlag -Force -ErrorAction SilentlyContinue
    Set-State @{ status = "running"; message = $(if ($DryRun) { "Test run in progress" } else { "Backing up..." });
                 pid = $PID; dryRun = [bool]$DryRun; startedAt = (Now); finishedAt = $null; logFile = $LogFile }

    # --- Pre-flight checks ----------------------------------------------------
    $problem = $null
    if (-not (Test-Path -LiteralPath $RcloneExe))    { $problem = "rclone not found at $RcloneExe" }
    elseif (-not (Test-Path -LiteralPath $ExcludesFile)) { $problem = "Excludes file not found: $ExcludesFile" }
    elseif ((& $RcloneExe listremotes) -notcontains "${RemoteName}:") { $problem = "rclone remote '${RemoteName}:' is not configured" }
    if ($problem) {
        Write-Log "ERROR: $problem"
        Set-State @{ status = "failed"; message = $problem; finishedAt = (Now); pid = $null
                     lastResult = "failed"; lastResultAt = (Now); lastResultMessage = $problem }
        exit 1
    }

    # --- Wait up to 30s for network/DNS ---------------------------------------
    $online = $false
    for ($i = 0; $i -lt 15; $i++) {
        try { Resolve-DnsName -Name $NetCheckHost -ErrorAction Stop | Out-Null; $online = $true; break }
        catch { Start-Sleep -Seconds 2 }
    }
    if (-not $online) {
        Write-Log "Skipped: network or DNS is not ready."
        Set-State @{ status = "skipped"; message = "Skipped: no network"; finishedAt = (Now); pid = $null }
        $code = 0; return
    }

    # --- Never run on metered connections (phone hotspot, capped data) -------
    # Applies to "Run now" too.
    $metered = Test-Metered
    if ($metered) {
        Write-Log "Skipped: metered connection ($metered)."
        Set-State @{ status = "skipped"; message = "Skipped: metered connection ($metered)"; finishedAt = (Now); pid = $null }
        $code = 0; return
    }

    # --- Safety: only work on a folder that has the expected layout -----------
    $listing = Get-RootListing
    if ($null -eq $listing) {
        $problem = "Could not list $Root on OneDrive; nothing was changed"
        Write-Log "ERROR: $problem"
        Set-State @{ status = "failed"; message = $problem; finishedAt = (Now); pid = $null
                     lastResult = "failed"; lastResultAt = (Now); lastResultMessage = $problem }
        exit 1
    }
    $unexpected = @($listing | Where-Object {
        $_ -ne "latest/" -and $_ -notmatch '^(_incomplete_)?\d{4}-\d{2}-\d{2}_\d{2}-\d{2}/$' })
    if ($unexpected.Count -gt 0) {
        $problem = "$Root contains items outside latest/ (e.g. $($unexpected[0])). Move the old backup into latest/ first; nothing was changed"
        Write-Log "ERROR: $problem"
        Write-Log "Unexpected items: $($unexpected -join ', ')"
        Set-State @{ status = "failed"; message = "Old backup layout: move it into latest/ first"; finishedAt = (Now); pid = $null
                     lastResult = "failed"; lastResultAt = (Now); lastResultMessage = "Old backup layout: move it into latest/ first" }
        exit 1
    }

    if (-not $DryRun) { try { Save-BackupsList $listing $null @() } catch {} }

    Write-Log "Home backup started$(if ($DryRun) { ' (TEST RUN - nothing will change)' })"
    Write-Log "Source:      $SourceDir"
    Write-Log "Destination: $Dest"
    Write-Log "History:     old versions of changed/deleted files go to $Root/$RunFolder"

    # --- Sync home folder to latest/, keeping old versions in the run folder --
    $rcloneArgs = @(
        "sync", $SourceDir, $Dest,
        "--backup-dir", "$Root/$RunFolder",
        "--exclude-from", $ExcludesFile,
        "--skip-links",
        "--retries", "5",
        "--retries-sleep", "10s",
        "--log-file", $LogFile,
        "--log-level", "INFO",
        "--stats", "1m",                                   # progress line every minute (the tray reads it)
        "--stats-one-line",
        "--user-agent", "ISV|rclone.org|rclone/v1.75"      # Microsoft's recommended label; labelled traffic is throttled less harshly
    )
    # Never back up this tool's own logs
    $srcRoot = $SourceDir.TrimEnd('\')
    if ($StateDir.StartsWith($srcRoot + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        $rcloneArgs += @("--exclude", "/" + $StateDir.Substring($srcRoot.Length + 1).Replace('\', '/') + "/**")
    }
    if ($DryRun) { $rcloneArgs += "--dry-run" }

    # Run rclone, checking every 15 seconds that the connection hasn't become metered
    # and whether the upload speed was changed in the tray. When the speed changes,
    # rclone is restarted with the new speed; the sync carries on where it was
    # (files already uploaded are skipped, same history folder).
    $meteredStop = $null
    do {
        $limit = Get-SpeedLimit
        if ($limit) {
            $lb = ConvertTo-LimitBytes $limit
            if ($lb -le 512KB)   { $t = 2; $c = 4 }
            elseif ($lb -le 2MB) { $t = 4; $c = 8 }
            else                 { $t = $Transfers; $c = $Checkers }
            $speedArgs = @("--transfers", $t, "--checkers", $c, "--bwlimit", $limit)
            Write-Log "Speed: limited to $limit/s ($t files at a time)"
        } else {
            $speedArgs = @("--transfers", $Transfers, "--checkers", $Checkers)
            Write-Log "Speed: full ($Transfers files at a time, no limit)"
        }

        $argLine = (($rcloneArgs + $speedArgs) | ForEach-Object { ConvertTo-Arg "$_" }) -join ' '
        $proc = Start-Process -FilePath $RcloneExe -ArgumentList $argLine -NoNewWindow -PassThru
        $null = $proc.Handle   # keeps ExitCode available after exit
        $restart = $false
        while (-not $proc.WaitForExit(15000)) {
            if (Test-Path $StopFlag) { continue }
            $m = Test-Metered
            if ($m) {
                $meteredStop = $m
                Write-Log "Switched to a metered connection ($m). Stopping the backup."
                try { $proc.Kill() } catch {}
                break
            }
            $newLimit = Get-SpeedLimit
            if ($newLimit -ne $limit) {
                Write-Log "Upload speed changed to $(if ($newLimit) { "$newLimit/s" } else { 'full speed' }). Restarting rclone with the new speed."
                $restart = $true
                try { $proc.Kill() } catch {}
                break
            }
        }
        $proc.WaitForExit()
        $code = $proc.ExitCode
    } while ($restart -and -not (Test-Path $StopFlag))

    if (Test-Path $StopFlag) {
        Remove-Item $StopFlag -Force -ErrorAction SilentlyContinue
        Write-Log "Stopped by user."
        if (-not $DryRun) {
            try {
                $pct = Get-LastLogPct $LogFile
                $mv  = Get-LogMovedCount $LogFile
                Save-BackupsList $null @{ name = $RunFolder; status = "stopped"; pct = $pct; moved = $mv } @()
            } catch { Write-Log "WARNING: could not save backups list: $($_.Exception.Message)" }
        }
        Set-State @{ status = "stopped"; message = "Stopped by user"; finishedAt = (Now); pid = $null
                     lastResult = "stopped"; lastResultAt = (Now); lastResultMessage = "Stopped by user" }
    }
    elseif ($meteredStop) {
        # Not a failure: the next run on a normal connection carries on where this stopped
        if (-not $DryRun) {
            try {
                $pct = Get-LastLogPct $LogFile
                $mv  = Get-LogMovedCount $LogFile
                Save-BackupsList $null @{ name = $RunFolder; status = "stopped"; pct = $pct; moved = $mv } @()
            } catch { Write-Log "WARNING: could not save backups list: $($_.Exception.Message)" }
        }
        Set-State @{ status = "stopped"; message = "Stopped: metered connection ($meteredStop)"; finishedAt = (Now); pid = $null }
        $code = 0
    }
    elseif ($code -eq 0) {
        # Only after a successful run: trim history (keep points if turned on, else older than $KeepHistoryDays)
        $histWarn = $null
        $planFields = @{}
        $mergedInto = @()
        try {
            $hc = Get-HistoryConfig
            if (-not $hc) { $histWarn = Remove-OldHistory $listing }
            else {
                $cur = Get-RootListing                       # fresh listing, includes this run's folder
                if ($null -eq $cur) { $histWarn = "could not list the history folders; nothing was removed" }
                else {
                    $plan = Get-KeepPlan $cur $hc.points
                    Write-Log "Keep points: latest, $(($hc.points | ForEach-Object { Format-Age $_ }) -join ', ') ago$(if ($hc.approved) { ' (on)' } else { ' (not on yet)' })"
                    Write-KeepPlan $plan
                    $planFields = @{ historyPlan = $plan.summary; historyPlanPoints = $hc.key; historyPlanAt = (Now) }
                    if ($DryRun) { Write-Log "History plan: test run, nothing changed" }
                    elseif ($hc.approved) {
                        foreach ($d in @($cur | ForEach-Object { $_.TrimEnd('/') } | Where-Object { $_ -match '^_incomplete_' })) {
                            if (-not (Remove-HistoryFolder $d "unfinished copy from an earlier version")) { $histWarn = "could not remove $d" }
                        }
                        $w = Invoke-KeepPlan $plan
                        $mergedInto = @($plan.actions | Where-Object { $_.type -eq "merge" } | ForEach-Object { $_.into } | Select-Object -Unique)
                        if ($w) { $histWarn = $w }
                    }
                    else {
                        Write-Log "Keep points are not turned on yet, so the $KeepHistoryDays-day rule applies"
                        $histWarn = Remove-OldHistory $listing
                    }
                }
            }
        } catch { $histWarn = "history clean-up error: $($_.Exception.Message)" }
        if ($histWarn) { Write-Log "WARNING: $histWarn" }
        $after = Get-RootListing
        $summary = $(if ($null -ne $after) { Get-HistorySummary $after } else { $null })
        if ($summary) { Write-Log "History now: $summary" }
        if ($null -ne $after) {
            try {
                if ($DryRun) { Save-BackupsList $after $null @() }
                else {
                    $rescan = @($RunFolder) + $mergedInto
                    Save-BackupsList $after @{ name = $RunFolder; status = "ok"; pct = 100; moved = $null } $rescan -FetchMissingSizes
                }
            } catch { Write-Log "WARNING: could not save backups list: $($_.Exception.Message)" }
        }

        $msg = $(if ($DryRun) { "Test run finished (nothing changed)" } elseif ($histWarn) { "Backup completed (history warning: $histWarn)" } else { "Backup completed" })
        Write-Log $msg
        $fields = @{ status = "ok"; message = $msg; finishedAt = (Now); pid = $null }
        if (-not $DryRun) { $fields += @{ lastResult = "ok"; lastResultAt = (Now); lastResultMessage = $msg; lastSuccessAt = (Now) } }
        if ($summary -and -not $DryRun) { $fields.history = $summary }
        foreach ($k in $planFields.Keys) { $fields[$k] = $planFields[$k] }
        Set-State $fields
    }
    else {
        $msg = "rclone exited with code $code"
        Write-Log "ERROR: $msg. See $LogFile"
        if (-not $DryRun) {
            try {
                $pct = Get-LastLogPct $LogFile
                $mv  = Get-LogMovedCount $LogFile
                Save-BackupsList $null @{ name = $RunFolder; status = "failed"; pct = $pct; moved = $mv } @()
            } catch { Write-Log "WARNING: could not save backups list: $($_.Exception.Message)" }
        }
        Set-State @{ status = "failed"; message = $msg; finishedAt = (Now); pid = $null
                     lastResult = "failed"; lastResultAt = (Now); lastResultMessage = $msg }
    }

    # --- Prune old logs -------------------------------------------------------
    Get-ChildItem -Path $StateDir -Filter "home-backup-*.log" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$KeepLogsDays) } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}
catch {
    $msg = "Script error: $($_.Exception.Message)"
    try { Write-Log "ERROR: $msg" } catch {}
    Set-State @{ status = "failed"; message = $msg; finishedAt = (Now); pid = $null
                 lastResult = "failed"; lastResultAt = (Now); lastResultMessage = $msg }
    $code = 1
}
finally {
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
exit $code
