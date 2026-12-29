# RecordCamerasApp 

Preview and record several cameras at once. Each camera records to its own file,
with sound from that camera's own microphone.

The original macOS app (Swift/SwiftUI) is in `RecordCamerasApp/`. The cross-platform
Python port, written for Windows, is in `recordcameras/`.

## Download

Get the app from the [Releases](https://github.com/cgvalle/RecordCamerasApp/releases) page. Nothing else needs to be installed:

| Platform | File | Notes |
|---|---|---|
| macOS 14+ (Apple Silicon and Intel) | `RecordCameras-macos-universal.dmg` | The Swift app. Drag it to Applications. It isn't notarized, so before the first launch run `xattr -dr com.apple.quarantine /Applications/RecordCameras.app` |
| Windows 10/11 x64 | `RecordCameras-windows-x64.exe` | The Python app, in a single file. Download and run it; it takes a few seconds to open. If SmartScreen warns, choose **More info → Run anyway** |
| Linux x64 (glibc 2.35+, e.g. Ubuntu 22.04) | `RecordCameras-linux-x64.tar.gz` | The Python app, without manual focus, exposure and white balance sliders. H.264 and HEVC need a supported graphics card; otherwise it records Motion JPEG. Unpack and run `RecordCameras/RecordCameras`. |

## Recording on several computers at once

Recording can start and stop at the same moment on several computers. Macs, Windows and
Linux PCs can be mixed. Each one chooses its own cameras and settings.

1. On the computer that will control the others, click **Sync off** in the bottom bar and
   choose **Server**. To collect everyone's videos there, also tick
   **Copy the clients' recordings**.
2. On each of the others, choose **Client**. Leave the server address empty and the
   client finds the server on the local network within a second or two. If it doesn't,
   enter the server's IP address.
3. Hover over the sync button on the server to see each client: its cameras, whether it
   is recording, files still to be copied, and any error.
4. Press **Record** on the server. Every client starts too, and all of them save into a
   folder with the same `YYYY-MM-DD_HH-MM-SS` name. **Stop** (or closing the server
   app) stops them all. The server can do this even with no cameras of its own selected.

The mode is remembered between launches.

### Copying to the server

With copying on, each client sends its videos when a recording stops. They arrive in the
server's session folder, in one folder per computer:

    2026-12-21_10-30-00/
        cam01.mp4             the server's own cameras
        LAB-PC-2/cam01.mp4    copied from a client
        LAB-PC-3/cam01.mp4

- Every copy is checked with SHA-256, and clients always keep their originals.
- Copying pauses while recording and retries if the connection drops. The queue is lost if
  the client app quits, so the app warns first; those files must then be copied by hand.
- Only recordings started by the server are copied.
- Every computer needs a version with this feature. v1.0.0 clients still start and stop, but don't copy.

### Network

It uses UDP port 47820 (discovery) and TCP ports 47821 (control) and 47822 (copying). If
Windows Firewall or macOS asks, allow the app. On Windows, set the network to Private if it is
Public. Traffic isn't encrypted, so use a network you trust.

The computers start within a few milliseconds of each other on a LAN. Each camera takes a
little longer to begin writing, so align clips by a clap or flash if you need
frame-accurate sync.

## Building and releasing

The [Build app](.github/workflows/build.yml) workflow builds all three packages and smoke-tests each one. To publish a release, push a commit to `main` whose message is just the version:

    git commit --allow-empty -m "v1.0.0" && git push

The workflow creates the `v1.0.0` tag on that commit and publishes the release with the packages attached. Pushing a version tag also works. Other pushes to `main` don't build anything. To build without releasing, run the workflow from the Actions tab and download the artifacts.

Package versions for the Windows and Linux builds are pinned in `packaging/requirements.txt`. The icon is drawn by `packaging/make_icon.py`. To change it, edit that script and run `uv run --with PySide6-Essentials python packaging/make_icon.py`.

## Python version (Windows)

### Run from source

1. Install Python 3.9 or newer from <https://www.python.org/downloads/> (tick "Add python.exe to PATH").
2. Double-click `run_windows.bat`. The first run creates `.venv` and installs the
   dependencies. After that it starts straight away.

Or by hand:

```bat
py -3 -m venv .venv
.venv\Scripts\pip install -r requirements.txt
.venv\Scripts\python -m recordcameras
```

### Build a standalone .exe

Run `build_windows.bat`. The app ends up in `dist\RecordCameras.exe`.
That single file is all you need to copy to the other PC.

### Usage

- Click cameras in the sidebar to select them. Each one gets a live preview.
- **Rotate** turns a camera's video 90° clockwise. The rotation is saved as metadata
  in the file, so the video isn't re-encoded.
- **Settings** sets the resolution, frame rate and codec. It also has focus, exposure
  and white balance (auto toggles and manual sliders) when the camera's driver supports them.
- **Record** (Ctrl+R) writes `camNN.mp4` files into a new `YYYY-MM-DD_HH-MM-SS` folder
  inside the output folder (default: your Videos folder).

### How it maps to the macOS version

| macOS (Swift)                                 | Python                                                                             |
|-----------------------------------------------|------------------------------------------------------------------------------------|
| AVFoundation capture session, movie output    | Qt Multimedia (`QCamera`, `QMediaCaptureSession`, `QMediaRecorder`)                |
| UVC requests over IOKit (focus, exposure)     | DirectShow `IAMCameraControl` / `IAMVideoProcAmp` through `comtypes`               |
| Mic matching by USB location ID               | Mic matching by Windows PnP ContainerId (same physical device), then device name   |
| Rotation angle on the file output connection  | ffmpeg remux after recording (`-c copy`, display-matrix metadata only)             |
| `.mp4` (H.264/HEVC), repackaged from `.mov` after recording. ProRes stays `.mov` | `.mp4` (H.264/HEVC/AV1). Motion JPEG uses `.mov` or `.mkv` |

Differences:

- **Frame rates.** Qt selects a camera *format*, so only each format's own frame
  rate can be chosen. Rates in between can't be set, as they can with AVFoundation.
- **Exposure units.** Windows drivers report exposure in log₂ seconds, so the slider
  moves in whole stops (… 1/64, 1/32, 1/16 s …).
- **Mic pairing.** As on macOS, a camera only gets a microphone when the match is
  unambiguous. Otherwise it records video only. The sidebar shows the paired mic
  under each camera's name.
