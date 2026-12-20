@echo off
setlocal
title SFSU Robocopy test
rem Keep this CMD and its PS1 together in the tools folder of the complete package.
rem Bypass applies only to this PowerShell process; no saved policy is changed.
rem Run it from the network share, on the source computer first (option 1), then the destination (option 2).
rem Optional: pass Backup or Restore to skip the menu.
if not exist "%~dp0Test-SfsuRobocopy.ps1" (
    echo Keep Test-SfsuRobocopy.ps1 beside this CMD launcher.
    pause
    exit /b 1
)
set "sfsuMode=%~1"
if /i "%sfsuMode%"=="Backup" goto run
if /i "%sfsuMode%"=="Restore" goto run
echo.
echo   SFSU Robocopy test
echo.
echo   1  Back up sample data   (source computer with a second drive, LAB04)
echo   2  Restore sample data   (destination computer, LAB03)
echo   3  Exit
echo.
choice /c 123 /n /m "Choose 1, 2 or 3: "
if errorlevel 3 exit /b 0
if errorlevel 2 (
    set "sfsuMode=Restore"
    goto run
)
if errorlevel 1 (
    set "sfsuMode=Backup"
    goto run
)
exit /b 1

:run
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Test-SfsuRobocopy.ps1" -Mode %sfsuMode% -Pause
exit /b %errorlevel%
