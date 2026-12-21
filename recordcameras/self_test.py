"""Smoke test for packaged builds, run by the build workflow: RecordCameras --self-test report.txt"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import time
import traceback
from pathlib import Path


def self_test(report_path: str) -> int:
    """Checks what can be checked without a camera: the bundled ffmpeg, saving a rotation, Qt
    Multimedia, network sync, the Windows camera control library and the window. Writes a report; returns 0 if
    everything passes."""
    os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
    from PySide6.QtGui import QIcon
    from PySide6.QtMultimedia import QMediaDevices
    from PySide6.QtWidgets import QApplication

    from . import file_copy, sync
    from .camera_manager import CameraManager, _ffmpeg, _write_rotation
    from .models import available_codecs, codec_label
    from .ui import MainWindow

    app = QApplication.instance() or QApplication(sys.argv[:1])
    report, failed = [], []

    def check(name, fn):
        try:
            report.append(f"ok    {name}: {fn()}")
        except Exception:
            failed.append(name)
            report.append(f"FAIL  {name}\n{traceback.format_exc()}")

    def need(cond, msg):
        if not cond:
            raise RuntimeError(msg)

    def run(*args):
        return subprocess.run([_ffmpeg(), *args], capture_output=True, text=True,
                              creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))

    def ffmpeg():
        exe = _ffmpeg()
        need(exe, "ffmpeg not found")
        if getattr(sys, "frozen", False):
            need(Path(sys._MEIPASS).resolve() in Path(exe).resolve().parents, f"not the bundled ffmpeg: {exe}")
        proc = run("-version")
        need(proc.returncode == 0, proc.stderr)
        return proc.stdout.splitlines()[0]

    def rotation():
        with tempfile.TemporaryDirectory() as tmp:
            clip = os.path.join(tmp, "clip.mp4")
            proc = run("-v", "error", "-f", "lavfi", "-i", "testsrc=size=320x240:rate=30:duration=1",
                       "-c:v", "mpeg4", clip)
            need(proc.returncode == 0, proc.stderr)
            err = _write_rotation(clip, 90)
            need(err is None, err)
            info = run("-hide_banner", "-i", clip).stderr  # exits with an error: no output file given
            need("rotation of -90" in info, f"no rotation in the file:\n{info}")
        return "90° saved"

    def multimedia():
        codecs = available_codecs()
        need(codecs, "no video encoders: the Qt Multimedia backend did not load")
        return (f"{', '.join(codec_label(c) for c in codecs)} | {len(QMediaDevices.videoInputs())} cameras, "
                f"{len(QMediaDevices.audioInputs())} microphones")

    def camera_control():
        import comtypes
        import comtypes.automation  # noqa: F401
        return f"comtypes {comtypes.__version__}"

    def network():
        """A server and a client on this computer: connect, then copy a file to the server."""
        sync.DISCOVERY_PORT, sync.CONTROL_PORT, file_copy.COPY_PORT = 47920, 47921, 47922  # not the real ones
        with tempfile.TemporaryDirectory() as tmp:
            here, there = CameraManager(), CameraManager()
            here.output_dir = Path(tmp, "server")
            source = Path(tmp, "client", "2026-01-01_10-00-00", "cam01.mp4")
            source.parent.mkdir(parents=True)
            source.write_bytes(os.urandom(5_000_000))
            server = sync.SyncServer(here, copy_files=True)
            client = sync.SyncClient(there, "127.0.0.1")
            try:
                need(server.error is None, server.error)
                wait(lambda: client._copy_port, "the client did not connect")
                client._sessions.add(source.parent.name)
                there.file_ready.emit(str(source))
                copy = here.output_dir / source.parent.name / file_copy.folder_name(sync.host_name()) / source.name
                wait(copy.exists, f"the file was not copied: {client.sender.error}")
                need(copy.read_bytes() == source.read_bytes(), "the copy is different")
            finally:
                client.close()
                server.close()
        return "connected, file copied"

    def wait(condition, message):
        deadline = time.monotonic() + 15
        while not condition():
            need(time.monotonic() < deadline, message)
            app.processEvents()
            time.sleep(0.01)

    def window():
        need(not QIcon(str(Path(__file__).with_name("icon.png"))).pixmap(64, 64).isNull(), "app icon not found")
        win = MainWindow()
        win.show()
        win.manager.refresh()
        app.processEvents()
        win.close()
        return app.platformName()

    check("ffmpeg", ffmpeg)
    check("rotation", rotation)
    check("multimedia", multimedia)
    check("network", network)
    if sys.platform == "win32":
        check("camera control", camera_control)
    check("window", window)
    report.append("FAILED: " + ", ".join(failed) if failed else "all passed")
    Path(report_path).write_text("\n".join(report) + "\n", encoding="utf-8")
    return 1 if failed else 0
