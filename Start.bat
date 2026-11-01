@echo off
rem DongleAudioSwitch - double-click to start (no console window, no admin rights needed)
start "" "%SystemRoot%\System32\conhost.exe" --headless "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0DongleAudioSwitch.ps1"
