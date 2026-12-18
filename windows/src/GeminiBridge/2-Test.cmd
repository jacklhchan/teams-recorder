@echo off
setlocal DisableDelayedExpansion
chcp 65001 >nul
"%~dp0GeminiBridge.exe" self-test
pause
