@echo off
setlocal
title SFSU Printer Event Log Collector
rem Copy this CMD and its PS1 together to the Windows 11 destination computer.
rem Bypass applies only to this PowerShell process; no saved policy is changed.
if not exist "%~dp0Collect-SfsuPrinterEvents.ps1" (
    echo Keep Collect-SfsuPrinterEvents.ps1 beside this CMD launcher.
    pause
    exit /b 1
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Collect-SfsuPrinterEvents.ps1" -Pause
exit /b %errorlevel%
