' Silent launcher for home-backup.ps1 (used by the timer). Extra arguments are passed through.
Set sh = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
extra = ""
For Each a In WScript.Arguments
    extra = extra & " " & a
Next
rc = sh.Run("powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & dir & "\home-backup.ps1""" & extra, 0, True)
WScript.Quit rc
