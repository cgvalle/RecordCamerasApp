# PyInstaller spec for the standalone Windows and Linux app (the Python version), ffmpeg included.
# The macOS app is the Swift version, built with Xcode instead.
#   pyinstaller --noconfirm --clean packaging/RecordCameras.spec
# Output: dist/RecordCameras.exe on Windows, dist/RecordCameras/ (folder with the executable) on Linux.
#
# Windows gets a single file, so the .exe works wherever it is copied. The cost is a slower start: it
# unpacks itself to a temp folder on every launch. Linux stays a folder. No UPX, which slows startup too.
import os
import sys

from PyInstaller.utils.hooks import collect_data_files

ROOT = os.path.dirname(SPECPATH)
ONE_FILE = sys.platform == "win32"

a = Analysis(
    [os.path.join(ROOT, "record_cameras.pyw")],
    pathex=[ROOT],
    datas=[(os.path.join(ROOT, "recordcameras", "icon.png"), "recordcameras")]  # window icon
    + collect_data_files("imageio_ffmpeg"),  # the ffmpeg binary
    hiddenimports=["comtypes.automation"] if sys.platform == "win32" else [],
    excludes=["tkinter"],
)
pyz = PYZ(a.pure)
exe = EXE(
    pyz,
    a.scripts,
    a.binaries if ONE_FILE else [],
    a.datas if ONE_FILE else [],
    exclude_binaries=not ONE_FILE,
    name="RecordCameras",
    console=False,
    upx=False,
    icon=os.path.join(SPECPATH, "icon.ico") if sys.platform == "win32" else None,
)
if not ONE_FILE:
    coll = COLLECT(exe, a.binaries, a.datas, name="RecordCameras", upx=False)
