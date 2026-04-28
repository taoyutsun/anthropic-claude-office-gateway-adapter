@echo off
setlocal
chcp 65001 >nul
title Claude in Office Codex Bridge Login
set "SCRIPT_DIR=%~dp0"
powershell.exe -NoLogo -ExecutionPolicy Bypass -File "%SCRIPT_DIR%Start-Claude-Office-CodexBridge-Login.ps1"
set "EXIT_CODE=%ERRORLEVEL%"
echo.
if not "%EXIT_CODE%"=="0" echo Login helper failed with exit code %EXIT_CODE%.
echo Press Enter to close this window.
set /p "="
exit /b %EXIT_CODE%

