@echo off
setlocal EnableExtensions
cd /d "%~dp0"

rem 1) Request administrator privileges (needed to write the EFI partition).
net session >nul 2>&1
if errorlevel 1 goto ELEVATE

rem 2) Locate ps1: env REFIND_NEXT_PS1 -> same folder -> refind-next.ps1
set "PS1=%REFIND_NEXT_PS1%"
if not defined PS1 set "PS1=%~dp0refind-next.ps1"
if not exist "%PS1%" (
  echo [ERROR] refind-next.ps1 not found.
  echo Keep this bat and refind-next.ps1 in the same folder.
  echo Looked at: %PS1%
  echo.
  pause
  exit /b 1
)

echo Starting NextBoot...
powershell -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*
set "RC=%ERRORLEVEL%"
echo.
pause
exit /b %RC%

:ELEVATE
powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
if errorlevel 1 (
  echo [ERROR] Failed to request administrator privileges.
  pause
)
exit /b
