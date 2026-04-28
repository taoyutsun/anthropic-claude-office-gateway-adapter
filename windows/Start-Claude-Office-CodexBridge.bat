@echo off
setlocal EnableExtensions EnableDelayedExpansion
chcp 65001 >nul
title Claude in Office Codex Bridge Launcher
set "INFO_FILE=%~dp0ClaudeOffice.current-gateway.txt"

powershell -NoLogo -ExecutionPolicy Bypass -File "%~dp0Start-Claude-Office-CodexBridge.ps1"
set "EXITCODE=%ERRORLEVEL%"

echo.
if "%EXITCODE%"=="0" (
  if exist "%INFO_FILE%" (
    for /f "usebackq tokens=1,* delims==" %%A in ("%INFO_FILE%") do (
      if /I "%%A"=="gateway_url" call :CopyGatewayUrl "%%B"
    )
    if defined COPIED_URL (
      echo Gateway URL copied to clipboard.
      echo !COPIED_URL!
    ) else (
      echo Gateway info file was found, but no gateway_url line was copied.
    )
  ) else (
    echo Gateway info file not found: %INFO_FILE%
  )
) else (
  echo Launcher failed with exit code %EXITCODE%.
)

echo.
set /p CLOSE_PROMPT=Press Enter to close this window.
exit /b %EXITCODE%

:CopyGatewayUrl
set "COPIED_URL=%~1"
<nul set /p "=%~1" | clip
exit /b 0

