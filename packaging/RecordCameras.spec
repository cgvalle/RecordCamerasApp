# PyInstaller spec for the standalone Windows and Linux app (the Python version), ffmpeg included.
# The macOS app is the Swift version, built with Xcode instead.
#   pyinstaller --noconfirm --clean packaging/RecordCameras.spec
# Output: dist/RecordCameras/ (folder with the executable).
#
# Built as a folder, not a single file: a one-file build unpacks itself to a temp folder on every
# launch, which makes startup several seconds slower. No UPX either, for the same reason.
import os
import sys

from PyInstaller.utils.hooks import collect_data_files

ROOT = os.path.dirname(SPECPATH)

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
    [],
    exclude_binaries=True,
    name="RecordCameras",
    console=False,
    upx=False,
    icon=os.path.join(SPECPATH, "icon.ico") if sys.platform == "win32" else None,
)
coll = COLLECT(exe, a.binaries, a.datas, name="RecordCameras", upx=False)
