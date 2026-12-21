"""Direct access to a webcam's focus, exposure and white balance on Windows.

Qt Multimedia doesn't offer these controls on Windows, but DirectShow does through
IAMCameraControl and IAMVideoProcAmp, which most UVC webcam drivers implement. As with
the UVC requests in the macOS app, values live in the camera itself, so they persist
until it is unplugged, whichever app set them.

On other platforms `CameraControl.open` returns None and the UI falls back to Qt's
generic focus / exposure / white balance modes.
"""
from __future__ import annotations

import math
import sys
from dataclasses import dataclass
from typing import Callable, Optional

# DirectShow property IDs and flags (strmif.h).
CAMERA_CONTROL_EXPOSURE = 4
CAMERA_CONTROL_FOCUS = 6
VIDEO_PROC_AMP_WHITE_BALANCE = 7
FLAG_AUTO = 0x1
FLAG_MANUAL = 0x2


@dataclass(frozen=True)
class Range:
    min: int
    max: int
    step: int
    default: int


class ManualControl:
    """One adjustable property, e.g. focus, with an optional auto mode."""

    def __init__(self, title: str, auto_title: str, iface, prop: int, rng: Range, caps: int,
                 label: Callable[[int], str], help_text: str):
        self.title = title
        self.auto_title = auto_title
        self.range = rng
        self.supports_auto = bool(caps & FLAG_AUTO)
        self.label = label
        self.help = help_text
        self._iface = iface
        self._prop = prop

    def read(self) -> tuple[Optional[int], Optional[bool]]:
        """(value, auto) as the camera reports them; None where it doesn't say."""
        try:
            value, flags = self._iface.Get(self._prop)
        except Exception:
            return None, None
        return value, bool(flags & FLAG_AUTO)

    def set_auto(self, on: bool) -> None:
        """Turns auto on or off. Off holds the value auto last chose (read first, so it
        isn't an old one)."""
        value, _ = self.read()
        if value is None:
            value = self.range.default
        try:
            self._iface.Set(self._prop, value, FLAG_AUTO if on else FLAG_MANUAL)
        except Exception:
            pass

    def set_value(self, value: int) -> int:
        """Sets a manual value (turning auto off). Returns the value actually sent."""
        r = self.range
        value = min(max(int(value), r.min), r.max)
        if r.step > 1:
            value = r.min + round((value - r.min) / r.step) * r.step
        try:
            self._iface.Set(self._prop, value, FLAG_MANUAL)
        except Exception:
            pass
        return value


def exposure_label(value: int) -> str:
    """DirectShow exposure is log2 seconds: -5 → 1/32 s."""
    seconds = math.pow(2, value)
    return f"{seconds:.1f} s" if seconds >= 0.5 else f"1/{round(1 / seconds)} s"


class CameraControl:
    def __init__(self, focus, exposure, white_balance, keep_alive):
        self.focus: Optional[ManualControl] = focus
        self.exposure: Optional[ManualControl] = exposure
        self.white_balance: Optional[ManualControl] = white_balance
        self._keep_alive = keep_alive  # COM objects that must outlive the controls

    @property
    def controls(self) -> list:
        return [c for c in (self.focus, self.exposure, self.white_balance) if c is not None]

    @staticmethod
    def open(device_id: str, name: str) -> Optional["CameraControl"]:
        """Opens the DirectShow filter behind a Qt camera. None if unavailable."""
        if sys.platform != "win32":
            return None
        try:
            return _open_dshow(device_id, name)
        except Exception:
            return None


# MARK: - DirectShow (Windows only)

def _open_dshow(device_id: str, name: str) -> Optional[CameraControl]:
    from ctypes import POINTER, byref, c_int, c_long, c_ulong, c_void_p, c_wchar_p

    import comtypes
    from comtypes import COMMETHOD, GUID, HRESULT, IUnknown
    from comtypes.automation import VARIANT

    class IPropertyBag(IUnknown):
        _iid_ = GUID("{55272A00-42CB-11CE-8135-00AA004BB851}")
        _methods_ = [
            COMMETHOD([], HRESULT, "Read", (["in"], c_wchar_p, "name"),
                      (["in"], POINTER(VARIANT), "var"), (["in"], c_void_p, "log")),
        ]

    class IMoniker(IUnknown):  # only up to BindToStorage; later methods aren't used
        _iid_ = GUID("{0000000F-0000-0000-C000-000000000046}")
        _methods_ = [
            COMMETHOD([], HRESULT, "GetClassID", (["in"], c_void_p, "clsid")),
            COMMETHOD([], HRESULT, "IsDirty"),
            COMMETHOD([], HRESULT, "Load", (["in"], c_void_p, "stm")),
            COMMETHOD([], HRESULT, "Save", (["in"], c_void_p, "stm"), (["in"], c_int, "clear")),
            COMMETHOD([], HRESULT, "GetSizeMax", (["in"], c_void_p, "size")),
            COMMETHOD([], HRESULT, "BindToObject", (["in"], c_void_p, "bc"), (["in"], c_void_p, "left"),
                      (["in"], POINTER(GUID), "riid"), (["out"], POINTER(POINTER(IUnknown)), "obj")),
            COMMETHOD([], HRESULT, "BindToStorage", (["in"], c_void_p, "bc"), (["in"], c_void_p, "left"),
                      (["in"], POINTER(GUID), "riid"), (["out"], POINTER(POINTER(IUnknown)), "obj")),
        ]

    class IEnumMoniker(IUnknown):
        _iid_ = GUID("{00000102-0000-0000-C000-000000000046}")
        _methods_ = [
            COMMETHOD([], HRESULT, "Next", (["in"], c_ulong, "celt"),
                      (["out"], POINTER(POINTER(IMoniker)), "moniker"), (["out"], POINTER(c_ulong), "fetched")),
        ]

    class ICreateDevEnum(IUnknown):
        _iid_ = GUID("{29840822-5B84-11D0-BD3B-00A0C911CE86}")
        _methods_ = [
            COMMETHOD([], HRESULT, "CreateClassEnumerator", (["in"], POINTER(GUID), "category"),
                      (["out"], POINTER(POINTER(IEnumMoniker)), "enum"), (["in"], c_ulong, "flags")),
        ]

    def control_methods():
        return [
            COMMETHOD([], HRESULT, "GetRange", (["in"], c_long, "prop"),
                      (["out"], POINTER(c_long), "min"), (["out"], POINTER(c_long), "max"),
                      (["out"], POINTER(c_long), "step"), (["out"], POINTER(c_long), "default"),
                      (["out"], POINTER(c_long), "caps")),
            COMMETHOD([], HRESULT, "Set", (["in"], c_long, "prop"), (["in"], c_long, "value"),
                      (["in"], c_long, "flags")),
            COMMETHOD([], HRESULT, "Get", (["in"], c_long, "prop"),
                      (["out"], POINTER(c_long), "value"), (["out"], POINTER(c_long), "flags")),
        ]

    class IAMCameraControl(IUnknown):
        _iid_ = GUID("{C6E13370-30AC-11D0-A18C-00A0C9118956}")
        _methods_ = control_methods()

    class IAMVideoProcAmp(IUnknown):
        _iid_ = GUID("{C6E13360-30AC-11D0-A18C-00A0C9118956}")
        _methods_ = control_methods()

    clsid_system_device_enum = GUID("{62BE5D10-60EB-11D0-BD3B-00A0C911CE86}")
    clsid_video_input_category = GUID("{860BB310-5D01-11D0-BD3B-00A0C911CE86}")

    # Importing comtypes initializes COM on this (the GUI) thread.
    dev_enum = comtypes.CoCreateInstance(clsid_system_device_enum, interface=ICreateDevEnum)
    enum = dev_enum.CreateClassEnumerator(byref(clsid_video_input_category), 0)
    if not enum:
        return None

    def read_prop(bag, key) -> str:
        v = VARIANT()
        try:
            bag.Read(key, byref(v), None)
            return str(v.value or "")
        except Exception:
            return ""

    # Collect (device path, friendly name, moniker) for every video input.
    devices = []
    while True:
        moniker, fetched = enum.Next(1)
        if not fetched or not moniker:
            break
        try:
            bag = moniker.BindToStorage(None, None, byref(IPropertyBag._iid_)).QueryInterface(IPropertyBag)
            devices.append((read_prop(bag, "DevicePath"), read_prop(bag, "FriendlyName"), moniker))
        except Exception:
            continue

    # Qt's camera id is the device's symbolic link, the same string as DirectShow's DevicePath.
    wanted = device_id.lower()
    match = next((m for path, _, m in devices if path and path.lower() == wanted), None)
    if match is None:
        named = [m for _, n, m in devices if n == name]
        match = named[0] if len(named) == 1 else None  # never guess between identical cameras
    if match is None:
        return None

    flt = match.BindToObject(None, None, byref(IUnknown._iid_))

    def query(iface):
        try:
            return flt.QueryInterface(iface)
        except Exception:
            return None

    cam_ctrl, proc_amp = query(IAMCameraControl), query(IAMVideoProcAmp)

    def make(iface, prop, title, auto_title, label, help_text) -> Optional[ManualControl]:
        if iface is None:
            return None
        try:
            lo, hi, step, default, caps = iface.GetRange(prop)
        except Exception:
            return None
        if hi <= lo or not caps & FLAG_MANUAL:
            return None
        rng = Range(lo, hi, max(1, step), default)
        return ManualControl(title, auto_title, iface, prop, rng, caps, label, help_text)

    focus = make(cam_ctrl, CAMERA_CONTROL_FOCUS, "Focus", "Autofocus", str,
                 "Dragging the slider turns autofocus off")
    exposure = make(cam_ctrl, CAMERA_CONTROL_EXPOSURE, "Exposure", "Auto exposure", exposure_label,
                    "Dragging the slider turns auto exposure off. Long exposures can lower the frame rate.")
    white_balance = make(proc_amp, VIDEO_PROC_AMP_WHITE_BALANCE, "White balance", "Auto white balance",
                         lambda v: f"{v} K", "Dragging the slider turns auto white balance off")
    if not (focus or exposure or white_balance):
        return None
    return CameraControl(focus, exposure, white_balance, keep_alive=(dev_enum, flt, cam_ctrl, proc_amp))
