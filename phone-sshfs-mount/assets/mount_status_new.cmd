@echo off
REM ===============================================================
REM  PhoneMount - status checker for the NEW rclone engine
REM  Pure ASCII content - cmd.exe on Chinese Windows uses code
REM  page 936; non-ASCII text can break parenthesis matching.
REM  Must stay in the SAME FOLDER as PhoneMount.ps1.
REM ===============================================================
setlocal EnableExtensions
set "PS1=%~dp0PhoneMount.ps1"

if not exist "%PS1%" (
    echo ERROR: PhoneMount.ps1 not found next to this file.
    pause
    exit /b 1
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%PS1%" status

echo.
echo Press any key to close.
pause >nul
