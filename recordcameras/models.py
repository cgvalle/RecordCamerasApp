"""Plain data types shared by the manager and the UI."""
from __future__ import annotations

from dataclasses import dataclass
from functools import lru_cache
from typing import Optional

from PySide6.QtMultimedia import QAudioDevice, QCamera, QCameraDevice, QMediaFormat


def qt_id(device) -> str:
    """A QCameraDevice / QAudioDevice id as text."""
    raw = device.id()
    return bytes(raw).decode("utf-8", "replace") if not isinstance(raw, str) else raw


@dataclass(frozen=True)
class VideoMode:
    """A resolution the camera offers."""
    width: int
    height: int

    @property
    def label(self) -> str:
        return f"{self.width} × {self.height}"

    @property
    def aspect(self) -> float:
        """Width / height."""
        return self.width / self.height if self.height > 0 else 16 / 9

    @property
    def area(self) -> int:
        return self.width * self.height


@dataclass
class CameraDevice:
    id: str
    device: QCameraDevice
    # The microphone built into the same physical device, if one was identified.
    mic: Optional[QAudioDevice]

    @property
    def name(self) -> str:
        return self.device.description()

    @property
    def mic_name(self) -> Optional[str]:
        return self.mic.description() if self.mic is not None else None


@dataclass
class CameraSettings:
    """The settings chosen for one camera. The manager keeps them per camera ID so they
    survive deselecting and reselecting the camera."""
    mode: VideoMode
    fps: float
    codec: QMediaFormat.VideoCodec
    focus: QCamera.FocusMode
    exposure: QCamera.ExposureMode
    white_balance: QCamera.WhiteBalanceMode


# MARK: - Codecs

VC = QMediaFormat.VideoCodec
FF = QMediaFormat.FileFormat

CODEC_LABELS = {
    VC.H264: "H.264",
    VC.H265: "HEVC (H.265)",
    VC.AV1: "AV1",
    VC.VP9: "VP9",
    VC.MotionJPEG: "Motion JPEG",
}

# Containers to try for each codec, most widely playable first.
_CONTAINERS = [(FF.MPEG4, ".mp4"), (FF.QuickTime, ".mov"), (FF.Matroska, ".mkv")]


@lru_cache(maxsize=None)
def container_for(codec: QMediaFormat.VideoCodec) -> Optional[tuple]:
    """(file format, extension) of the first container that can hold `codec`, or None."""
    for file_format, ext in _CONTAINERS:
        if codec in QMediaFormat(file_format).supportedVideoCodecs(QMediaFormat.ConversionMode.Encode):
            return file_format, ext
    return None


@lru_cache(maxsize=None)
def _available_codecs() -> tuple:
    return tuple(c for c in CODEC_LABELS if container_for(c) is not None)


def available_codecs() -> list:
    """Codecs this computer can encode."""
    return list(_available_codecs())


def codec_label(codec) -> str:
    return CODEC_LABELS.get(codec, str(codec))


def fps_label(fps: float) -> str:
    return f"{fps:g} fps"


# Labels for Qt's own (generic) image modes, used only when DirectShow controls aren't available.
FOCUS_LABELS = {
    QCamera.FocusMode.FocusModeAuto: "Auto",
    QCamera.FocusMode.FocusModeAutoNear: "Auto (near)",
    QCamera.FocusMode.FocusModeAutoFar: "Auto (far)",
    QCamera.FocusMode.FocusModeHyperfocal: "Hyperfocal",
    QCamera.FocusMode.FocusModeInfinity: "Infinity",
    QCamera.FocusMode.FocusModeManual: "Manual",
}
EXPOSURE_LABELS = {
    QCamera.ExposureMode.ExposureAuto: "Auto",
    QCamera.ExposureMode.ExposureManual: "Manual",
}
WHITE_BALANCE_LABELS = {
    QCamera.WhiteBalanceMode.WhiteBalanceAuto: "Auto",
    QCamera.WhiteBalanceMode.WhiteBalanceManual: "Manual",
    QCamera.WhiteBalanceMode.WhiteBalanceSunlight: "Sunlight",
    QCamera.WhiteBalanceMode.WhiteBalanceCloudy: "Cloudy",
    QCamera.WhiteBalanceMode.WhiteBalanceShade: "Shade",
    QCamera.WhiteBalanceMode.WhiteBalanceTungsten: "Tungsten",
    QCamera.WhiteBalanceMode.WhiteBalanceFluorescent: "Fluorescent",
    QCamera.WhiteBalanceMode.WhiteBalanceFlash: "Flash",
    QCamera.WhiteBalanceMode.WhiteBalanceSunset: "Sunset",
}
