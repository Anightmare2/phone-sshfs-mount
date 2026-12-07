' ===============================================================
'  PhoneMount - silent "disconnect" helper for Explorer context menu
'
'  Invoked by the shell verb registered with install_shell_menu.ps1.
'  %1 is the drive path (e.g. "Y:\" or "Y:"). It is passed to
'  PhoneMount.ps1 as:  unmount -Drive Y:
'
'  Why a VBS wrapper: the whole point is ZERO windows. Starting
'  powershell.exe directly from the registry verb would flash a
'  console; sh.Run(..., 0, False) hides it and does not wait.
'
'  Pure ASCII on purpose: wscript reads .vbs using the system ANSI
'  code page (936); non-ASCII text here would be mangled.
'
'  Trailing-backslash trap: a quoted argument ending in "\" makes
'  CommandLineToArgvW treat the closing quote as escaped, so the
'  argument gets misparsed. Strip it before quoting.
' ===============================================================
Option Explicit

Dim sh, fso, here, ps1, arg, drive, cmdLine, logFile, ts, userProfile
Set sh  = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

here = fso.GetParentFolderName(WScript.ScriptFullName)
ps1  = here & "\PhoneMount.ps1"
If Not fso.FileExists(ps1) Then
    userProfile = sh.ExpandEnvironmentStrings("%USERPROFILE%")
    ps1 = userProfile & "\.workbuddy\skills\phone-sshfs-mount\scripts\PhoneMount.ps1"
End If
If Not fso.FileExists(ps1) Then WScript.Quit 1

arg = ""
If WScript.Arguments.Count > 0 Then arg = WScript.Arguments(0)
drive = Trim(arg)
If Len(drive) > 0 And Right(drive, 1) = "\" Then drive = Left(drive, Len(drive) - 1)

logFile = sh.ExpandEnvironmentStrings("%TEMP%") & "\phonemount_last.log"
Set ts = fso.OpenTextFile(logFile, 8, True)
ts.WriteLine Now & "  unmount drive " & drive
ts.Close

cmdLine = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden " & _
          "-File """ & ps1 & """ unmount -Drive """ & drive & """"
sh.Run cmdLine, 0, False
