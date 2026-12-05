@echo off
setlocal DisableDelayedExpansion
chcp 65001 >nul
if not exist "%~dp0scripts\Start-BookConverter.ps1" (
    echo ERROR: scripts\Start-BookConverter.ps1 not found.
    pause
    exit /b 1
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Start-BookConverter.ps1" -Mode Update %*
set "result=%ERRORLEVEL%"
echo.
if not "%result%"=="0" echo BookConverter update failed: %result%
pause
exit /b %result%
