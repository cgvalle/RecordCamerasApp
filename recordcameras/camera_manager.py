"""Per-camera capture/recording and the manager that coordinates all cameras."""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import threading
import time
from datetime import datetime
from pathlib import Path
from typing import Optional

from PySide6.QtCore import QCoreApplication, QObject, QStandardPaths, QTimer, QUrl, Signal
from PySide6.QtMultimedia import (
    QAudioInput, QCamera, QCameraFormat, QMediaCaptureSession, QMediaDevices, QMediaFormat,
    QMediaRecorder, QVideoFrameFormat, QVideoSink,
)

from .camera_control import CameraControl
from .mic_matching import container_ids, match_mics
from .models import (
    CameraDevice, CameraSettings, VideoMode, available_codecs, container_for, qt_id,
)

def _rounded(fps: float) -> float:
    return round(fps * 100) / 100


def _mode(fmt: QCameraFormat) -> VideoMode:
    size = fmt.resolution()
    return VideoMode(size.width(), size.height())


def _pixel_rank(fmt: QCameraFormat) -> int:
    """Prefer uncompressed formats when the camera offers the same size and rate both
    ways: Motion JPEG costs CPU to decode before it can be re-encoded."""
    return 1 if fmt.pixelFormat() == QVideoFrameFormat.PixelFormat.Format_Jpeg else 0


def _ffmpeg() -> Optional[str]:
    try:
        import imageio_ffmpeg
        return imageio_ffmpeg.get_ffmpeg_exe()
    except Exception:
        return shutil.which("ffmpeg")


def _write_rotation(path: str, degrees: int) -> Optional[str]:
    """Stores a clockwise display rotation in the file (metadata only, no re-encode).
    Returns an error message, or None on success."""
    exe = _ffmpeg()
    if exe is None:
        return "Rotation was not saved: ffmpeg not found (pip install imageio-ffmpeg)."
    root, ext = os.path.splitext(path)
    tmp = f"{root}.rotating{ext}"
    flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    attempts = [
        # ffmpeg ≥ 6: counter-clockwise degrees.
        [exe, "-y", "-v", "error", "-display_rotation", str((360 - degrees) % 360), "-i", path,
         "-map", "0", "-c", "copy", tmp],
        # Older ffmpeg: clockwise "rotate" tag.
        [exe, "-y", "-v", "error", "-i", path, "-map", "0", "-c", "copy",
         "-metadata:s:v:0", f"rotate={degrees}", tmp],
    ]
    last_error = ""
    for cmd in attempts:
        proc = subprocess.run(cmd, capture_output=True, text=True, creationflags=flags)
        if proc.returncode == 0 and os.path.exists(tmp):
            os.replace(tmp, path)
            return None
        last_error = proc.stderr.strip().splitlines()[-1:] or [""]
        last_error = last_error[0]
    if os.path.exists(tmp):
        os.remove(tmp)
    return f"Rotation was not saved to {os.path.basename(path)}: {last_error}"


# MARK: - Per-camera recorder

class CameraRecorder(QObject):
    """One camera's capture session: preview, settings and recording."""

    changed = Signal()
    _rotation_error = Signal(str)  # from the ffmpeg worker thread

    @classmethod
    def make(cls, camera: CameraDevice, rotation: int, settings: Optional[CameraSettings],
             on_error) -> Optional["CameraRecorder"]:
        """Returns a configured recorder, or None after reporting why."""
        if camera.device.isNull() or not camera.device.videoFormats():
            on_error(f"Could not configure a capture session for '{camera.name}'.\n"
                     "The device may have been unplugged or not support any format.")
            return None
        recorder = cls(camera)
        recorder.set_rotation(rotation)
        if settings is not None:
            recorder.apply(settings)
        return recorder

    def __init__(self, camera: CameraDevice):
        super().__init__()
        self.camera = camera
        self.is_recording = False
        self.error_message: Optional[str] = None
        # Clockwise rotation in degrees (0, 90, 180, 270), written into the recorded file.
        self.rotation = 0
        # True when the camera's own microphone was added to the session.
        self.has_audio = False
        # Why the camera's microphone is not being recorded, if it has one.
        self.audio_note: Optional[str] = None
        self.codec = (available_codecs() or [QMediaFormat.VideoCodec.H264])[0]
        self._recording_rotation = 0
        # Called with the path of each finished file, maybe from a worker thread.
        self.on_file = lambda path: None

        self.qcamera = QCamera(camera.device)
        self.session = QMediaCaptureSession()
        self.session.setCamera(self.qcamera)
        self.sink = QVideoSink()
        self.session.setVideoSink(self.sink)
        self.recorder = QMediaRecorder()
        self.session.setRecorder(self.recorder)
        self._add_audio_input()

        # Direct control of focus / exposure / white balance; None when unavailable.
        self.control = CameraControl.open(camera.id, camera.name)

        self.qcamera.setCameraFormat(self._default_format())
        self.qcamera.errorOccurred.connect(self._on_camera_error)
        self.qcamera.activeChanged.connect(lambda _: self.changed.emit())
        self.recorder.recorderStateChanged.connect(self._on_recorder_state)
        self.recorder.errorOccurred.connect(self._on_recorder_error)
        self._rotation_error.connect(self._set_error)

    def _add_audio_input(self) -> None:
        """Adds the camera's own microphone. Never falls back to another mic, so each
        file only ever contains sound from the device that recorded its video."""
        mic = self.camera.mic
        if mic is None:
            return
        if mic.isNull():
            self.audio_note = f"'{self.camera.mic_name}' could not be opened"
            return
        self.audio_input = QAudioInput(mic)
        self.session.setAudioInput(self.audio_input)
        self.has_audio = True

    def _default_format(self) -> QCameraFormat:
        """1080p if offered, else 720p, else the largest; at the rate nearest 30 fps."""
        modes = self.modes
        mode = next((m for m in modes if (m.width, m.height) == (1920, 1080)), None) \
            or next((m for m in modes if (m.width, m.height) == (1280, 720)), None) \
            or modes[0]
        return self._find_format(mode, self.closest_rate(30, mode)) or self.camera.device.videoFormats()[0]

    # MARK: Settings

    @property
    def settings(self) -> CameraSettings:
        """The settings the camera is actually using right now."""
        fmt = self.qcamera.cameraFormat()
        if fmt.isNull():
            fmt = self._default_format()
        return CameraSettings(
            mode=_mode(fmt), fps=_rounded(fmt.maxFrameRate()), codec=self.codec,
            focus=self.qcamera.focusMode(), exposure=self.qcamera.exposureMode(),
            white_balance=self.qcamera.whiteBalanceMode(),
        )

    @property
    def modes(self) -> list:
        """Resolutions the camera offers, largest first."""
        return sorted({_mode(f) for f in self.camera.device.videoFormats()}, key=lambda m: -m.area)

    def frame_rates(self, mode: VideoMode) -> list:
        """Frame rates available at `mode`, fastest first. (Qt selects a format, not a
        rate inside its range, so each format's nominal rate is what can be set.)"""
        return sorted({_rounded(f.maxFrameRate()) for f in self.camera.device.videoFormats()
                       if _mode(f) == mode}, reverse=True)

    def closest_rate(self, fps: float, mode: VideoMode) -> float:
        """The available rate at `mode` nearest to `fps`."""
        rates = self.frame_rates(mode)
        return min(rates, key=lambda r: abs(r - fps)) if rates else fps

    def _find_format(self, mode: VideoMode, fps: float) -> Optional[QCameraFormat]:
        """A camera format of `mode` running at `fps`, preferring
        the current one when it already fits."""
        current = self.qcamera.cameraFormat()
        others = sorted(self.camera.device.videoFormats(), key=_pixel_rank)
        for f in ([current] if not current.isNull() else []) + others:
            if _mode(f) == mode and abs(f.maxFrameRate() - fps) < 0.01:
                return f
        return None

    @property
    def focus_modes(self) -> list:
        return [m for m in QCamera.FocusMode if self.qcamera.isFocusModeSupported(m)]

    @property
    def exposure_modes(self) -> list:
        return [m for m in QCamera.ExposureMode if self.qcamera.isExposureModeSupported(m)]

    @property
    def white_balance_modes(self) -> list:
        return [m for m in QCamera.WhiteBalanceMode if self.qcamera.isWhiteBalanceModeSupported(m)]

    def apply(self, s: CameraSettings) -> None:
        """Applies `s` to the camera. Settings the camera doesn't support are skipped,
        and the UI then shows what the camera kept."""
        fmt = self._find_format(s.mode, s.fps)
        if fmt is not None and fmt != self.qcamera.cameraFormat():
            active = self.qcamera.isActive()
            if active:
                self.qcamera.stop()
            self.qcamera.setCameraFormat(fmt)
            if active:
                self.qcamera.start()

        # Only change modes the user changed: re-setting one could undo the manual controls.
        if s.focus != self.qcamera.focusMode() and self.qcamera.isFocusModeSupported(s.focus):
            self.qcamera.setFocusMode(s.focus)
        if s.exposure != self.qcamera.exposureMode() and self.qcamera.isExposureModeSupported(s.exposure):
            self.qcamera.setExposureMode(s.exposure)
        if (s.white_balance != self.qcamera.whiteBalanceMode()
                and self.qcamera.isWhiteBalanceModeSupported(s.white_balance)):
            self.qcamera.setWhiteBalanceMode(s.white_balance)

        if s.codec in available_codecs():
            self.codec = s.codec
        self.changed.emit()

    def set_rotation(self, degrees: int) -> None:
        """Sets the clockwise rotation stored in the recorded file."""
        self.rotation = degrees
        self.changed.emit()

    # MARK: Preview

    def start_preview(self) -> None:
        if not self.qcamera.isActive():
            self.qcamera.start()

    def stop_preview(self) -> None:
        self.qcamera.stop()

    @property
    def is_running(self) -> bool:
        return self.qcamera.isActive()

    def wait_until_running(self, timeout: float) -> None:
        """Keeps the UI responsive until the camera is running or the timeout elapses."""
        deadline = time.monotonic() + timeout
        while not self.qcamera.isActive() and time.monotonic() < deadline:
            QCoreApplication.processEvents()
            time.sleep(0.02)

    # MARK: Recording

    def start_recording(self, path_without_ext: Path) -> None:
        file_format, ext = container_for(self.codec) or (QMediaFormat.FileFormat.MPEG4, ".mp4")
        media = QMediaFormat(file_format)
        media.setVideoCodec(self.codec)
        if self.has_audio:
            audio = media.supportedAudioCodecs(QMediaFormat.ConversionMode.Encode)
            if QMediaFormat.AudioCodec.AAC in audio:
                media.setAudioCodec(QMediaFormat.AudioCodec.AAC)
        self.recorder.setMediaFormat(media)
        self.recorder.setQuality(QMediaRecorder.Quality.HighQuality)
        s = self.settings
        self.recorder.setVideoResolution(s.mode.width, s.mode.height)
        self.recorder.setVideoFrameRate(s.fps)

        self.error_message = None
        self._recording_rotation = self.rotation
        self.recorder.setOutputLocation(QUrl.fromLocalFile(str(path_without_ext) + ext))
        self.recorder.record()

    def stop_recording(self) -> None:
        self.recorder.stop()

    def _on_recorder_state(self, state) -> None:
        recording = state == QMediaRecorder.RecorderState.RecordingState
        if self.is_recording and state == QMediaRecorder.RecorderState.StoppedState:
            path = self.recorder.actualLocation().toLocalFile()
            degrees, on_file = self._recording_rotation, self.on_file
            if path and os.path.exists(path):
                if degrees:
                    def work():
                        err = _write_rotation(path, degrees)
                        on_file(path)
                        if err:
                            self._rotation_error.emit(err)

                    threading.Thread(target=work, daemon=True).start()
                else:
                    on_file(path)
        self.is_recording = recording
        self.changed.emit()

    def _on_recorder_error(self, _error, message: str) -> None:
        self._set_error(message or "Recording failed.")

    def _on_camera_error(self, _error, message: str) -> None:
        self._set_error(message or "The camera reported an error. It may be in use by another app, "
                                   "or blocked in Settings → Privacy & security → Camera.")

    def _set_error(self, message: str) -> None:
        self.error_message = message
        self.changed.emit()

    def close(self) -> None:
        if self.is_recording:
            self.recorder.stop()
        self.qcamera.stop()


# MARK: - Session manager

class CameraManager(QObject):
    changed = Signal()
    tick = Signal()  # elapsed time changed (only the timer needs to redraw)
    error = Signal(str)
    recording_started = Signal(str)  # session folder name (used to sync other PCs)
    recording_stopped = Signal()
    file_ready = Signal(str)  # a recorded file is complete, rotation included

    def __init__(self):
        super().__init__()
        self.cameras: list = []
        self.selected_ids: set = set()
        self.recorders: dict = {}
        self.is_recording = False
        self.elapsed = 0.0
        movies = QStandardPaths.writableLocation(QStandardPaths.StandardLocation.MoviesLocation)
        self.output_dir = Path(movies or Path.home())
        self.last_session_dir: Optional[Path] = None
        # Clockwise rotation per camera ID, kept when a camera is deselected and reselected.
        self._rotations: dict = {}
        # Capture settings per camera ID, kept the same way.
        self._settings: dict = {}
        self._containers: dict = {}
        self._container_key: Optional[frozenset] = None

        self._timer = QTimer(self)
        self._timer.setInterval(100)
        self._timer.timeout.connect(self._tick)
        self._start_time = 0.0

        # Refresh automatically when cameras or microphones are plugged in or removed.
        self._media_devices = QMediaDevices()
        self._media_devices.videoInputsChanged.connect(self.refresh)
        self._media_devices.audioInputsChanged.connect(self.refresh)

    # MARK: Discovery

    def refresh(self) -> None:
        video = QMediaDevices.videoInputs()
        audio = QMediaDevices.audioInputs()

        # Looking up container IDs takes a moment; only redo it when the devices change.
        key = frozenset(qt_id(d) for d in [*video, *audio])
        if key != self._container_key:
            self._containers = container_ids()
            self._container_key = key

        mics = match_mics(video, audio, self._containers)
        self.cameras = [CameraDevice(qt_id(d), d, mics.get(qt_id(d))) for d in video]

        # Drop cameras that were unplugged (unless they're recording; the recorder reports the error).
        present = {c.id for c in self.cameras}
        if not self.is_recording:
            for cid in list(self.selected_ids - present):
                self._remove(cid)
        self.changed.emit()

    # MARK: Selection

    def toggle(self, camera: CameraDevice) -> None:
        if self.is_recording:
            return
        if camera.id in self.selected_ids:
            self._remove(camera.id)
        else:
            recorder = CameraRecorder.make(camera, self._rotations.get(camera.id, 0),
                                           self._settings.get(camera.id), self.error.emit)
            if recorder is not None:
                recorder.changed.connect(self.changed)
                recorder.on_file = self.file_ready.emit
                self.recorders[camera.id] = recorder
                self.selected_ids.add(camera.id)
                recorder.start_preview()
        self.changed.emit()

    def _remove(self, cid: str) -> None:
        recorder = self.recorders.pop(cid, None)
        if recorder is not None:
            try:
                recorder.changed.disconnect(self.changed)
            except (RuntimeError, TypeError):
                pass
            recorder.close()
            recorder.deleteLater()
        self.selected_ids.discard(cid)

    def update_settings(self, camera: CameraDevice, **changes) -> None:
        """Changes one camera's capture settings. Not allowed while recording."""
        recorder = self.recorders.get(camera.id)
        if self.is_recording or recorder is None:
            return
        old = recorder.settings
        new = CameraSettings(**{**old.__dict__, **changes})
        # A new resolution may not offer the current frame rate.
        if new.mode != old.mode:
            new.fps = recorder.closest_rate(new.fps, new.mode)
        self._settings[camera.id] = new
        recorder.apply(new)

    def rotate(self, camera: CameraDevice) -> None:
        """Rotates a camera's recording 90° clockwise. Not allowed while recording."""
        recorder = self.recorders.get(camera.id)
        if self.is_recording or recorder is None:
            return
        degrees = (recorder.rotation + 90) % 360
        self._rotations[camera.id] = degrees
        recorder.set_rotation(degrees)

    @property
    def selected(self) -> list:
        """Cameras in the order they appear in the discovered list (stable for file naming)."""
        return [c for c in self.cameras if c.id in self.selected_ids]

    # MARK: Recording

    def start_recording(self, session: Optional[str] = None, allow_empty: bool = False) -> None:
        """Starts every selected camera. `session` names the output folder (a server passes
        its own, so every PC uses the same name). With `allow_empty`, starts the session
        even with no cameras selected (a sync server with no cameras of its own)."""
        selected = self.selected
        if self.is_recording or not (selected or allow_empty):
            return
        session = session or datetime.now().strftime("%Y-%m-%d_%H-%M-%S")
        folder = self.output_dir / session
        if selected:
            try:
                folder.mkdir(parents=True, exist_ok=True)
            except OSError as e:
                self.error.emit(f"Cannot create output folder:\n{e}")
                return
            self.last_session_dir = folder

        started = []
        for i, cam in enumerate(selected):
            recorder = self.recorders.get(cam.id)
            if recorder is None:
                continue
            if not recorder.is_running:
                recorder.start_preview()
                recorder.wait_until_running(timeout=3)
            if not recorder.is_running:
                for r in started:
                    r.stop_recording()
                self.error.emit(f"'{cam.name}' did not start. Try deselecting and reselecting it.")
                return
            recorder.start_recording(folder / f"cam{i + 1:02d}")
            started.append(recorder)

        self.is_recording = True
        self._start_time = time.monotonic()
        self._timer.start()
        self.changed.emit()
        self.recording_started.emit(session)

    def stop_recording(self) -> None:
        if not self.is_recording:
            return
        for cam in self.selected:
            recorder = self.recorders.get(cam.id)
            if recorder is not None:
                recorder.stop_recording()
        self._timer.stop()
        self.is_recording = False
        self.elapsed = 0.0
        self.changed.emit()
        self.recording_stopped.emit()

    def _tick(self) -> None:
        self.elapsed = time.monotonic() - self._start_time
        self.tick.emit()

    # MARK: Output folder

    def reveal_last_session(self) -> None:
        path = self.last_session_dir
        if path is None:
            return
        if sys.platform == "win32":
            subprocess.Popen(["explorer", str(path)])
        elif sys.platform == "darwin":
            subprocess.Popen(["open", str(path)])
        else:
            subprocess.Popen(["xdg-open", str(path)])

    def shutdown(self) -> None:
        """Stops recording and waits (up to 10 s) for the files to be finalized."""
        if self.is_recording:
            self.stop_recording()
            deadline = time.monotonic() + 10
            while any(r.is_recording for r in self.recorders.values()) and time.monotonic() < deadline:
                QCoreApplication.processEvents()
                time.sleep(0.02)
        for cid in list(self.recorders):
            self._remove(cid)
