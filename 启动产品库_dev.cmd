@echo off
chcp 65001 >nul
cd /d "%~dp0"
echo Starting 集刻产品库 (dev, port 8766) ...
echo.
"C:\Users\Bone\.workbuddy\binaries\python\versions\3.13.12\python.exe" -m tools.productlib.server --port 8766
echo.
echo [stopped] press any key to close
pause >nul
