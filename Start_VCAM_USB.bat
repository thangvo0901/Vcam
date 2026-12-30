@echo off
setlocal enabledelayedexpansion
chcp 65001 >nul
title VCAM USB-to-Web Bridge (http://127.0.0.1:8899)
cd /d "%~dp0"

set "PY_EXE="

REM 1. Prefer Python Launcher (never hits Microsoft Store stub)
if exist "%LOCALAPPDATA%\Programs\Python\Launcher\py.exe" (
    set "PY_EXE=%LOCALAPPDATA%\Programs\Python\Launcher\py.exe"
    set "PY_ARGS=-3"
)

REM 2. Direct lookup in standard per-user Python installs (Python312, Python311, etc.)
if not defined PY_EXE (
    for /d %%D in ("%LOCALAPPDATA%\Programs\Python\Python3*") do (
        if exist "%%~D\python.exe" (
            set "PY_EXE=%%~D\python.exe"
            set "PY_ARGS="
        )
    )
)

REM 3. Direct lookup in C:\Python3*
if not defined PY_EXE (
    for /d %%D in ("C:\Python3*") do (
        if exist "%%~D\python.exe" (
            set "PY_EXE=%%~D\python.exe"
            set "PY_ARGS="
        )
    )
)

REM 4. Fallback to PATH while strictly ignoring Microsoft Store WindowsApps stub
if not defined PY_EXE (
    for /f "delims=" %%P in ('where python 2^>nul') do (
        echo "%%P" | findstr /i "WindowsApps" >nul
        if errorlevel 1 (
            if not defined PY_EXE (
                set "PY_EXE=%%P"
                set "PY_ARGS="
            )
        )
    )
)

if not defined PY_EXE (
    echo [LOI] Khong tim thay Python 3. Vui long cai tai https://www.python.org/downloads/
    pause
    exit /b 1
)

"%PY_EXE%" %PY_ARGS% "tools\vcam_usb_bridge.py"
pause
