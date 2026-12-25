@echo off
setlocal
cd /d "%~dp0..\.." || exit /b 1
set "PYTHONUTF8=1"
set "PL_HOME=%TEMP%\gtick-build-%RANDOM%-%RANDOM%\data"
set "PL_DB="
if exist ".venv-win\Scripts\python.exe" goto python_ready
where py >nul 2>nul || (echo Install CPython 3.11 x64 with Python Launcher first. & exit /b 1)
py -3.11 -c "import sys" >nul 2>nul
if not errorlevel 1 (
    py -3.11 -m venv .venv-win || exit /b 1
    goto python_ready
)
py -3.12 -c "import sys" >nul 2>nul
if not errorlevel 1 (
    py -3.12 -m venv .venv-win || exit /b 1
    goto python_ready
)
py -3.13 -m venv .venv-win || exit /b 1
:python_ready
set "PY=%CD%\.venv-win\Scripts\python.exe"
"%PY%" -c "import sys,struct; assert sys.platform=='win32' and struct.calcsize('P')==8 and (3,11)<=sys.version_info[:2]<=(3,13),'Require Windows Python 3.11-3.13 x64'" || exit /b 1
"%PY%" -m pip install -r tools\productlib\requirements-build.txt || exit /b 1
if /i "%~1"=="--prebuilt" goto frontend_ready
pushd tools\productlib\frontend || exit /b 1
call npm ci --no-audit --no-fund || exit /b 1
call npm test || exit /b 1
call npm run build || exit /b 1
popd
:frontend_ready
if not exist "tools\productlib\web-app-dist\index.html" (echo Missing built frontend. & exit /b 1)
"%PY%" tools\productlib\tests\association_report.py || exit /b 1
"%PY%" tools\productlib\tests\stability_upgrade.py || exit /b 1
"%PY%" tools\productlib\tests\ocr_rotation.py || exit /b 1
"%PY%" tools\productlib\tests\ocr_stability.py || exit /b 1
"%PY%" tools\productlib\tests\duplicate_inherit.py || exit /b 1
"%PY%" tools\productlib\checks\package_smoke.py || exit /b 1
"%PY%" tools\productlib\build_portable.py --zip || exit /b 1
echo [OK] Windows green ZIP generated and frozen program smoke test passed.
exit /b 0
