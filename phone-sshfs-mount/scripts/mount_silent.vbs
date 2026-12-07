' ===============================================================
'  PhoneMount - silent launcher (NO console window at all)
'
'  Why this file exists:
'    rclone.exe is a console program. Starting it from a .cmd/.ps1
'    leaves a visible console window in the taskbar; closing that
'    window sends CTRL_CLOSE_EVENT and kills rclone -> drive drops.
'    PhoneMount.ps1 now starts rclone with SW_HIDE + DETACHED_PROCESS,
'    so rclone itself has no window. This launcher hides the *caller*
'    window too, so a double-click produces zero windows.
'
'  Pure ASCII on purpose: script files with non-ASCII text are read
'  with the system ANSI code page (936) and can be mangled. Paths are
'  resolved at runtime via %USERPROFILE%, never hard-coded here.
'
'  This file works both inside the skill folder and as a copy on the
'  Desktop: it looks for PhoneMount.ps1 next to itself first, then
'  falls back to the skill install path.
'
'  NOTE: deliberately NO "cmd.exe /c ... > log 2>&1" wrapper.
'  cmd /c strips the outer quotes only when exactly two quotes are
'  present; with four (quoted ps1 + quoted log) it mis-parses.
'
'  AUTO MODE (2026-11-12): passes -AutoMode. PhoneMount.ps1 decides
'  by itself whether we are at home or away:
'    * at home    -> turn OFF Tailscale --accept-routes, local direct
'    * away       -> start/connect Tailscale, turn the subnet route ON
'  Detection is a real local TCP probe of the registered phones' SSH
'  ports, with the tunnel route removed first. No SSID white-list,
'  no manual choice: every launcher in this folder does the same.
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
    MsgBox "PhoneMount.ps1 not found." & vbCrLf & _
           "Put this launcher next to PhoneMount.ps1, or install the skill first.", _
           16, "PhoneMount"
    WScript.Quit 1
End If

logFile = sh.ExpandEnvironmentStrings("%TEMP%") & "\phonemount_last.log"
Set ts = fso.OpenTextFile(logFile, 8, True)
ts.WriteLine Now & "  launch mount (auto, -AutoMode)"
ts.Close

' Run( , 0, False): 0 = hidden window, False = do not wait.
' -WindowStyle Hidden is a second guard for the PowerShell host.
' Single-layer quoting: only the ps1 path needs quotes.
cmdLine = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden " & _
          "-File """ & ps1 & """ mount -AutoMode"
sh.Run cmdLine, 0, False
