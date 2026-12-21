@echo off
rem Builds a standalone RecordCameras.exe (in dist\RecordCameras\) with PyInstaller.
setlocal
cd /d "%~dp0"

if not exist .venv (
    py -3 -m venv .venv || goto :error
)
call .venv\Scripts\activate.bat || goto :error
python -m pip install --upgrade pip || goto :error
python -m pip install -r packaging\requirements.txt || goto :error

pyinstaller --noconfirm --clean packaging\RecordCameras.spec || goto :error

echo.
echo Done. Run dist\RecordCameras\RecordCameras.exe
exit /b 0

:error
echo Build failed.
exit /b 1
