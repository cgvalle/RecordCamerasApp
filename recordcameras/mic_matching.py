"""Pairs each camera with the microphone built into the same physical device.

On Windows a USB webcam's camera and microphone share one PnP *ContainerId*, which
identifies the physical device exactly (even for two identical webcams), so that is the
strongest signal. Device names are the fallback. A camera without a confident,
unambiguous match gets no microphone, and each microphone goes to at most one camera,
so a file never contains sound from a different device than its video.
"""
from __future__ import annotations

import re
import subprocess
import sys
from typing import Optional

from .models import qt_id

_GENERIC = {"camera", "microphone", "mic", "audio", "video", "webcam", "hd", "array"}

# Root container shared by every device built into the PC; it says nothing about which
# internal mic belongs to which internal camera, unless there is only one of each.
_ROOT_CONTAINER = "{00000000-0000-0000-FFFF-FFFFFFFFFFFF}"


def base_name(name: str) -> str:
    """Lowercased device name without generic words like "camera" or "microphone".
    Windows writes mics as "Microphone (2- Logitech BRIO)"; the "2-" is dropped too."""
    name = re.sub(r"\(\s*\d+\s*-\s*", "(", name.lower())
    words = re.split(r"[^0-9a-z]+", name)
    return " ".join(w for w in words if w and w not in _GENERIC)


def _camera_key(camera_id: str) -> str:
    """Qt's camera id is a symbolic link like
    \\\\?\\usb#vid_046d&pid_085e&mi_00#7&2b3c&0&0000#{guid}\\global; its PnP instance id is
    USB\\VID_046D&PID_085E&MI_00\\7&2B3C&0&0000."""
    s = camera_id
    if s.startswith("\\\\?\\"):
        s = s[4:]
    parts = s.split("#")
    return "\\".join(parts[:3]).upper() if len(parts) >= 3 else s.upper()


def _audio_key(audio_id: str) -> str:
    """Qt's audio id is the endpoint id {0.0.1.00000000}.{guid}; the PnP instance id is
    SWD\\MMDEVAPI\\{0.0.1.00000000}.{guid}."""
    return audio_id.replace("#", "\\").split("\\")[-1].upper()


def container_ids() -> dict:
    """PnP instance id → ContainerId for cameras and audio endpoints (Windows only)."""
    if sys.platform != "win32":
        return {}
    script = (
        "$ErrorActionPreference='SilentlyContinue';"
        "Get-PnpDevice -PresentOnly -Class Camera,Image,AudioEndpoint |"
        " Get-PnpDeviceProperty -KeyName DEVPKEY_Device_ContainerId |"
        " ForEach-Object { \"$($_.InstanceId)`t$($_.Data)\" }"
    )
    try:
        out = subprocess.run(
            ["powershell", "-NoProfile", "-NonInteractive", "-Command", script],
            capture_output=True, text=True, timeout=20,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        ).stdout
    except Exception:
        return {}
    result = {}
    for line in out.splitlines():
        instance, _, container = line.strip().partition("\t")
        if instance and container:
            result[instance.upper()] = container.strip().upper()
    return result


def _containers_by_key(containers: dict) -> tuple:
    cams, mics = {}, {}
    for instance, container in containers.items():
        if instance.startswith("SWD\\MMDEVAPI\\"):
            mics[_audio_key(instance)] = container
        else:
            cams[instance] = container
    return cams, mics


def _score(cam, mic, cam_container: Optional[str], mic_container: Optional[str]) -> int:
    """How strongly a microphone appears to belong to the same device as a camera (0 = unrelated)."""
    # Same physical device: certain.
    if cam_container and cam_container == mic_container and cam_container != _ROOT_CONTAINER:
        return 100

    score = 0
    # Both built into the PC: plausible; ties with other internal devices make it ambiguous.
    if cam_container and cam_container == mic_container:
        score += 2

    # Names: "Logitech BRIO" / "Microphone (Logitech BRIO)".
    cam_name, mic_name = base_name(cam.description()), base_name(mic.description())
    if len(cam_name) >= 3 and len(mic_name) >= 3:
        if cam_name == mic_name:
            score += 2
        elif cam_name.startswith(mic_name) or mic_name.startswith(cam_name):
            score += 1
    return score


def match_mics(cameras: list, mics: list, containers: dict) -> dict:
    """camera id → QAudioDevice for every confidently matched camera."""
    cam_containers, mic_containers = _containers_by_key(containers)

    candidates = []  # (camera id, mic id, mic, score)
    for cam in cameras:
        cid = qt_id(cam)
        cc = cam_containers.get(_camera_key(cid))
        for mic in mics:
            mid = qt_id(mic)
            s = _score(cam, mic, cc, mic_containers.get(_audio_key(mid)))
            if s > 0:
                candidates.append((cid, mid, mic, s))

    result, used_cams, used_mics = {}, set(), set()
    for score in sorted({c[3] for c in candidates}, reverse=True):
        level = [c for c in candidates if c[3] == score and c[0] not in used_cams and c[1] not in used_mics]
        for cid, mid, mic, _ in level:
            # Only accept a pair when neither side has an equally good alternative
            # (e.g. two identical webcams): guessing could mix sources.
            cam_ties = sum(1 for c in level if c[0] == cid)
            mic_ties = sum(1 for c in level if c[1] == mid)
            if cam_ties == 1 and mic_ties == 1:
                result[cid] = mic
        # Tied candidates are ambiguous; don't let them fall through to weaker matches.
        for cid, mid, _, _ in level:
            used_cams.add(cid)
            used_mics.add(mid)
    return result
