@echo off
setlocal DisableDelayedExpansion
chcp 65001 >nul
if "%~1"=="" (
  echo Drag one recording onto 3-Send.cmd.
  pause
  exit /b 2
)
"%~dp0GeminiBridge.exe" send --file "%~f1"
pause
