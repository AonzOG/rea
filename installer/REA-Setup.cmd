@echo off
rem ---------------------------------------------------------------------------
rem  REA Setup - Windows entry point
rem
rem  Resolves its own folder, preflights the companion script, then hands over
rem  to the PowerShell wizard. The console window stays open on failure so the
rem  message is readable instead of disappearing.
rem ---------------------------------------------------------------------------
setlocal EnableExtensions
title REA Setup

set "SETUP_DIR=%~dp0"
if "%SETUP_DIR:~-1%"=="\" set "SETUP_DIR=%SETUP_DIR:~0,-1%"
set "SETUP_PS1=%SETUP_DIR%\REA-Setup.ps1"

if not exist "%SETUP_PS1%" (
  echo.
  echo REA Setup cannot continue.
  echo.
  echo The companion script is missing:
  echo   "%SETUP_PS1%"
  echo.
  echo Keep REA-Setup.cmd and REA-Setup.ps1 in the same folder, then run this
  echo file again. If you downloaded only the .cmd file, download the folder.
  echo.
  pause
  exit /b 2
)

set "PS_EXE=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%PS_EXE%" set "PS_EXE=powershell.exe"

"%PS_EXE%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%SETUP_PS1%" %*
set "RC=%ERRORLEVEL%"

if not "%RC%"=="0" (
  echo.
  echo REA Setup exited with code %RC%.
  echo Review the log written under the installation folder's logs\ directory.
  echo.
  pause
)
exit /b %RC%
