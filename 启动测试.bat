@echo off
chcp 65001 >nul
title MangaDL Frontend Test
cd /d "%~dp0"

REM Port: set MANGADL_PORT below. OPEN_BROWSER=1 opens browser after start.
set MANGADL_HOST=127.0.0.1
set MANGADL_PORT=5000
set MANGADL_OPEN_BROWSER=1

echo ============================================
echo  MangaDL  http://%MANGADL_HOST%:%MANGADL_PORT%
echo  Press Ctrl+C to stop
echo ============================================
python server.py

pause
