@echo off
rem Sets up a virtual environment on first run, then starts the app.
setlocal
cd /d "%~dp0"
if not exist .venv (
    py -3 -m venv .venv || goto :error
    .venv\Scripts\python -m pip install -r requirements.txt || goto :error
)
start "" .venv\Scripts\pythonw.exe record_cameras.pyw
exit /b 0
:error
echo Setup failed. Is Python 3.9+ installed (https://www.python.org/downloads/)?
pause
exit /b 1
