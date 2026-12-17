@echo off
rem Windows launcher for Get-DxpBlobs.ps1: double-click it, or run it from any terminal.
rem Bypasses the PowerShell execution policy for this script only, and keeps the window
rem open at the end when started without arguments (double-click).
setlocal
rem A PowerShell 7 terminal passes on its own module path, which breaks Windows PowerShell 5.1.
rem Cleared here (for this run only), PowerShell rebuilds the right one.
set "PSModulePath="
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Get-DxpBlobs.ps1" %*
set "RC=%ERRORLEVEL%"
if "%~1"=="" (
  echo.
  pause
)
exit /b %RC%
