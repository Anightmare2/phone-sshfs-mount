' ===============================================================
'  PhoneMount - AUTO launcher (no console window)
'
'  Kept under its old name for the user's convenience, but it is now
'  identical to mount_silent.vbs: both pass -AutoMode only.
'    * at home  -> local direct, Tailscale subnet route OFF
'    * away     -> Tailscale service/connection started automatically,
'                  subnet route ON, home subnet auto-discovered
'
'  Do NOT hard-code IPs here. devices.json is the single source of
'  truth; auto-discovery makes static DHCP binding unnecessary even
'  on a router that has no "address reservation" feature.
'
'  Pure ASCII on purpose: script files with non-ASCII text are
'  read with the system ANSI code page (936) and can be mangled.
' ===============================================================
Option Explicit

Dim sh, fso, here, ps1, logFile, cmdLine, userProfile, ts
Set sh  = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

here = fso.GetParentFolderName(WScript.ScriptFullName)
ps1  = here & "\PhoneMount.ps1"
If Not fso.FileExists(ps1) Then
    userProfile = sh.ExpandEnvironmentStrings("%USERPROFILE%")
    ps1 = userProfile & "\.workbuddy\skills\phone-sshfs-mount\scripts\PhoneMount.ps1"
End If

If Not fso.FileExists(ps1) Then
    MsgBox "PhoneMount.ps1 not found.", 16, "PhoneMount"
    WScript.Quit 1
End If

logFile = sh.ExpandEnvironmentStrings("%TEMP%") & "\phonemount_last.log"
Set ts = fso.OpenTextFile(logFile, 8, True)
ts.WriteLine Now & "  launch mount (auto, -AutoMode)"
ts.Close

' Run( , 0, False): 0 = hidden window, False = do not wait.
' Single-layer quoting: only the ps1 path needs quotes.
cmdLine = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden " & _
          "-File """ & ps1 & """ mount -AutoMode"
sh.Run cmdLine, 0, False
