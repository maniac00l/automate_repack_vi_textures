@echo off
setlocal
set "SCRIPT=%~dp0RUN-ONE-TEST.ps1"

if not exist "%SCRIPT%" (
  echo ERROR: RUN-ONE-TEST.ps1 was not found beside this launcher.
  pause
  exit /b 2
)

where pwsh.exe >nul 2>&1
if errorlevel 1 (
  echo ERROR: PowerShell 7 is required. The script uses ProcessStartInfo.ArgumentList.
  echo Install PowerShell 7, then run this launcher again.
  pause
  exit /b 3
)

pwsh.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "RC=%ERRORLEVEL%"
echo.
if not "%RC%"=="0" echo The census runner exited with code %RC%. Review the newest log/report.
if "%RC%"=="0" echo Census completed. No source or game texture was modified.
pause
exit /b %RC%
