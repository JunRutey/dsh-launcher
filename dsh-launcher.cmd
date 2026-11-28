@echo off
rem ============================================================================
rem  dsh-launcher - double-click to open the interactive menu
rem
rem  Uses PowerShell 7 (pwsh) when available, otherwise falls back to the
rem  built-in Windows PowerShell. Both work: dsh-common.ps1 avoids any
rem  PowerShell 7 only syntax.
rem
rem  Keep this file ASCII only. cmd.exe parses batch files with the OEM code
rem  page, so UTF-8 Chinese comments here would be misread and break parsing.
rem ============================================================================
setlocal
chcp 65001 >nul

where pwsh >nul 2>nul
if %ERRORLEVEL% EQU 0 (
    pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0dsh-launcher.ps1" %*
) else (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0dsh-launcher.ps1" %*
)

set "RC=%ERRORLEVEL%"
endlocal & exit /b %RC%
