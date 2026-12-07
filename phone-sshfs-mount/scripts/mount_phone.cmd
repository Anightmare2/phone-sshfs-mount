@echo off
REM ===============================================================
REM  PhoneMount - Windows launcher
REM  Pure ASCII on purpose: cmd.exe on Chinese Windows uses code
REM  page 936; non-ASCII text in a .bat can break parenthesis
REM  matching and make the window flash-and-close.
REM ===============================================================
setlocal EnableExtensions
set "DIR=%~dp0"
set "PS1=%DIR%PhoneMount.ps1"

if not exist "%PS1%" (
    echo ERROR: PhoneMount.ps1 not found next to this file.
    pause
    exit /b 1
)

where powershell >nul 2>&1
if errorlevel 1 (
    echo ERROR: powershell not found.
    pause
    exit /b 1
)

if "%~1"=="" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%PS1%" mount -AutoMode
) else (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*
)

REM DEBUG ENTRY (double-click, no args): keep the window open so the
REM per-device results and "N phones mounted" summary stay on screen.
REM User preference 2026-11-10; do NOT remove the pause again to "avoid
REM a taskbar window" -- rclone is launched with SW_HIDE +
REM DETACHED_PROCESS, so this console is not attached to any mount and
REM closing it does not drop drives.
REM Scripted calls WITH arguments (status / unmount / -HostIP ...) must
REM NOT pause, otherwise automation would hang forever.
REM For a zero-window double-click, use mount_silent.vbs instead.
if "%~1"=="" (
    echo.
    echo   ---- mount finished; results above ----
    echo   Press any key to close.
    pause >nul
)
