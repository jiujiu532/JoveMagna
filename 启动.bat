@echo off
chcp 65001 >nul
cd /d "%~dp0"
if not exist "jovecomic.exe" (
    echo [Error] jovecomic.exe not found. Please run build first.
    pause
    exit /b 1
)
echo Starting jovecomic v2 (Go HTTP/2 Engine)...
start "" http://127.0.0.1:5000
jovecomic.exe --host 127.0.0.1 --port 5000
pause
