@echo off
chcp 65001 >nul
title VCAM USB-to-Web Bridge (http://127.0.0.1:8899)
cd /d "%~dp0"

where python >nul 2>&1
if %errorlevel%==0 (
    python "tools\vcam_usb_bridge.py"
) else (
    where py >nul 2>&1
    if %errorlevel%==0 (
        py -3 "tools\vcam_usb_bridge.py"
    ) else (
        echo [LOI] May tinh chua cai Python 3. Vui long cai Python tai https://www.python.org/downloads/
        pause
        exit /b 1
    )
)
pause
