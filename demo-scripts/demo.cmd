@echo off
REM demo.cmd - launcher for the demo menu (double-click or run from cmd).
REM
REM Why this wrapper exists: double-clicking a .ps1 opens it in Notepad instead
REM of running it, and the default execution policy may block a .ps1 script.
REM This wrapper calls powershell.exe with -ExecutionPolicy Bypass and keeps the
REM window open on error so the message is readable.
REM
REM IMPORTANT: this file is ASCII on purpose. cmd.exe reads .cmd files in the
REM console code page (CP866 on Russian Windows), so UTF-8 Cyrillic turns into
REM garbage and breaks command parsing. All Cyrillic text lives in demo.ps1.
REM
REM Usage: demo.cmd
REM        demo.cmd -RunAll

setlocal

set "SCRIPT_DIR=%~dp0"

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_DIR%demo.ps1" %*
set "EXIT_CODE=%ERRORLEVEL%"

if not "%EXIT_CODE%"=="0" (
    echo.
    echo [!] Menu exited with code %EXIT_CODE%.
    pause
)

endlocal & exit /b %EXIT_CODE%
