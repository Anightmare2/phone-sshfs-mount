@echo off
REM ===============================================================
REM  PhoneMount - launcher for the NEW rclone engine (multi-device)
REM  Pure ASCII on purpose: cmd.exe on Chinese Windows uses code
REM  page 936; non-ASCII text in a .bat can break parenthesis
REM  matching and make the window flash-and-close.
REM
REM  This file must stay in the SAME FOLDER as PhoneMount.ps1.
REM  It locates the script via %~dp0, so no Chinese path is ever
REM  hard-coded here.
REM ===============================================================
setlocal EnableExtensions
set "PS1=%~dp0PhoneMount.ps1"

if not exist "%PS1%" (
    echo ERROR: PhoneMount.ps1 not found next to this file.
    echo.
    echo Fix: use the launcher in
    echo      Desktop\PhoneMount_Project\02_rclone_package
    echo      instead of this file.
    pause
    exit /b 1
)

where powershell >nul 2>&1
if errorlevel 1 (
    echo ERROR: powershell not found in PATH.
    pause
    exit /b 1
)

if "%~1"=="" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%PS1%" mount
) else (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*
)

echo.
echo Press any key to close.
pause >nul
