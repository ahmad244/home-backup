# Home Backup

Backs up your Windows home folder to OneDrive (or any
[rclone](https://rclone.org) remote) on a timer, keeps a dated history of
changed and deleted files, and adds a tray icon with a panel to watch and
control it.

## Layout

```
install-home-backup.ps1    installs or updates it (copies src\, sets up the timer)
src/
    home-backup.ps1        the backup: rclone sync with dated history, keep points
    home-backup-tray.ps1   tray icon and panel (WPF)
    excludes.example.txt   example list of what not to back up
    excludes.txt           your own list (optional, not in git; copy the example)
    home-backup.vbs        silent launcher used by the timer
    home-backup-tray.vbs   silent launcher for the tray icon
```

The installer copies `src\` to the install folder (default
`%USERPROFILE%\scripts\home-backup`) and writes `settings.json` there. The
scripts read `settings.json` on every run. To change the code, edit `src\`
and run the installer again.

## What you get

- **Backup every 6 hours** (configurable). Missed runs happen as soon as the PC
  is back on. After the first run, only changes are uploaded.
- **Nothing is lost.** The cloud folder holds:
  ```
  windows-home-backup/
      latest/              <- always a full copy of your home folder
      2026-12-30_18-00/    <- old versions of files changed or deleted in that run
      ...
  ```
  Dated folders are kept 7 days, or longer with keep points (below).
- **Stops on metered connections** (hotspot, capped data), even mid-run.
- **Tray icon and panel** (follows Windows light/dark):
  - status, progress bar, speed and time left
  - Back up now / Stop, Test run (changes nothing)
  - Scheduled backups switch, with "turn back on in 1 hour / 4 hours / tomorrow"
  - Skip next run
  - Upload speed slider, 128 KB/s to full speed
  - **Keep backups from:** a timeline where you place up to 15 points
    (12 hr, 3 d, 7 d ...). One backup near each point is kept as a full
    restore point. The real backups on OneDrive show under it, with how
    complete each one is.
  - Live log (like `tail -f`), logs folder, excluded files, OneDrive link
- Start menu shortcut "Home Backup" to reopen the tray icon.

## Before you start (one time)

1. Install rclone, then reopen PowerShell:
   ```powershell
   winget install Rclone.Rclone
   ```
2. Connect OneDrive:
   ```powershell
   rclone config
   ```
   `n` (new remote) -> name `onedrive` -> storage `onedrive` -> leave client
   id/secret empty -> region `global` -> advanced config `n` -> web browser `y`
   (sign in) -> connection type `1` -> pick "OneDrive (business)" or
   "OneDrive (personal)", **not** "PersonalCacheLibrary" -> `y` -> `y` -> `q`
3. Check it:
   ```powershell
   rclone lsd onedrive:
   ```

## Install

Optional: to choose what's skipped before the first backup, copy
`src\excludes.example.txt` to `src\excludes.txt` and edit it. Without it the
installer uses the example. Later, edit `excludes.txt` in the install folder.

From the repo folder:

```powershell
powershell -ExecutionPolicy Bypass -File .\install-home-backup.ps1
```

Options (all optional):

| Option | Default | Meaning |
|---|---|---|
| `-RemoteName` | `onedrive` | rclone remote name from step 2 |
| `-RemoteFolder` | `windows-home-backup` | cloud folder for the backup (use a new one) |
| `-IntervalHours` | `6` | how often to run |
| `-KeepHistoryDays` | `7` | days of dated history to keep (0 = forever) |
| `-InstallDir` | `$HOME\scripts\home-backup` | where the scripts and logs go |
| `-RcloneExe` | auto | only if rclone is not found automatically |

Then click the tray icon > **Test run**, check the log, and choose
**Back up now** (or wait for the timer). The first run uploads everything, so
do it on a normal connection; it can take hours.

## Uninstall

```powershell
powershell -ExecutionPolicy Bypass -File .\install-home-backup.ps1 -Uninstall
```

Removes the timer, tray icon and Start menu shortcut. Leaves the scripts, logs
and your cloud backup.

## Update

Pull or edit, then run the installer again. It replaces the scripts, keeps
your `excludes.txt`, and rewrites `settings.json` from the options you pass.
Close the tray icon first (right-click > Exit tray) so the new version starts.

## Important

The cloud backup folder must contain only `latest/` and dated history folders.
If it holds anything else, the backup refuses to run and changes nothing. Use a
folder only this backup uses.

## License

[MIT](LICENSE)
