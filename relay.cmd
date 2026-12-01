@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0"

if not exist "frpc.toml" (
  echo First run: no frpc.toml found, generating configuration...
  echo.
  powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup-relay.ps1" %*
  if errorlevel 1 (
    echo.
    echo Setup failed. See the messages above.
    pause
    exit /b 1
  )
  echo.
  echo Configuration ready. Starting relay...
  echo.
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-relay.ps1"
set EC=%ERRORLEVEL%
echo.
echo frpc exited with code %EC%.
pause
exit /b %EC%