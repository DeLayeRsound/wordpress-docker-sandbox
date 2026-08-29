@echo off
setlocal
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\ngrok.ps1" -OpenBrowser
set "exitCode=%ERRORLEVEL%"
if not "%exitCode%"=="0" (
    echo.
    echo [ERROR] ngrok startup failed. Diagnostics are shown above.
    pause
)
exit /b %exitCode%
