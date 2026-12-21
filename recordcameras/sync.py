"""Starts and stops recording on several PCs at once.

One PC runs as the **server**. Every second it broadcasts a UDP beacon on the local
network. PCs running as **clients** hear it and connect to the server over TCP. When
the server starts or stops recording, every connected client does the same, using the
server's session folder name, so the files from all PCs land in folders with the same
name. Cameras and settings are chosen on each PC. If the server is set to, it also collects
the clients' files after each recording (see file_copy.py).

Messages are JSON, one per line:
  server → client  {"type": "hello", "name": ..., "copy_port": 47822 to collect files, else 0}
                   {"type": "start", "session": "2026-12-02_10-30-00"}
                   {"type": "stop"}
                   {"type": "ping"}
  client → server  {"type": "status", "name", "recording", "cameras", "error",
                    "copying": files still to be copied}
"""
from __future__ import annotations

import json
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Optional

from PySide6.QtCore import QObject, QSysInfo, QTimer, Signal
from PySide6.QtNetwork import (
    QAbstractSocket, QHostAddress, QNetworkInterface, QTcpServer, QTcpSocket, QUdpSocket,
)

from . import file_copy
from .camera_manager import CameraManager
from .file_copy import FileReceiver, FileSender, is_safe_name

DISCOVERY_PORT = 47820  # UDP: server beacons
CONTROL_PORT = 47821    # TCP: server ← clients
MAGIC = "recordcameras-sync"
PROTOCOL = 1
BEACON_INTERVAL_MS = 1000
PING_INTERVAL_MS = 2000
TIMEOUT_S = 7.0  # a peer silent this long is considered gone


def host_name() -> str:
    return QSysInfo.machineHostName() or "PC"


def _ip(address: QHostAddress) -> str:
    """IPv4 text, also for IPv4-mapped IPv6 addresses (::ffff:192.168.1.5)."""
    text = address.toString()
    return text[7:] if text.lower().startswith("::ffff:") else text


def _encode(message: dict) -> bytes:
    return (json.dumps(message) + "\n").encode()


class _LineReader:
    """Splits a TCP stream into JSON messages."""

    def __init__(self):
        self._buffer = b""

    def feed(self, data: bytes) -> list:
        self._buffer += data
        *lines, self._buffer = self._buffer.split(b"\n")
        messages = []
        for line in lines:
            try:
                msg = json.loads(line)
                if isinstance(msg, dict):
                    messages.append(msg)
            except ValueError:
                pass
        return messages


# MARK: - Server

@dataclass
class ClientInfo:
    address: str
    name: str = ""
    recording: bool = False
    cameras: int = 0
    error: Optional[str] = None
    copying: int = 0
    last_seen: float = 0.0

    @property
    def label(self) -> str:
        return self.name or self.address


class SyncServer(QObject):
    changed = Signal()

    def __init__(self, manager: CameraManager, copy_files: bool = False):
        super().__init__()
        self.manager = manager
        self.clients: dict = {}  # QTcpSocket → ClientInfo
        self._readers: dict = {}
        self.error: Optional[str] = None

        self._tcp = QTcpServer(self)
        self._tcp.newConnection.connect(self._on_new_connection)
        if not self._tcp.listen(QHostAddress.SpecialAddress.AnyIPv4, CONTROL_PORT):
            self.error = f"Can't listen on port {CONTROL_PORT}: {self._tcp.errorString()}"

        # Collects the clients' files into <session folder>/<client name>/.
        self.receiver: Optional[FileReceiver] = None
        self._session_dirs: dict = {}
        if copy_files and self.error is None:
            try:
                self.receiver = FileReceiver(self._session_folder)
                self.receiver.received.connect(self._on_file_received)
            except OSError as e:
                self.error = f"Can't listen on port {file_copy.COPY_PORT}: {e.strerror or e}"
                self._tcp.close()

        self._udp = QUdpSocket(self)
        self._beacon_timer = QTimer(self, interval=BEACON_INTERVAL_MS, timeout=self._send_beacon)
        self._ping_timer = QTimer(self, interval=PING_INTERVAL_MS, timeout=self._ping)
        if self.error is None:
            self._beacon_timer.start()
            self._ping_timer.start()
            self._send_beacon()

        manager.recording_started.connect(self._on_started)
        manager.recording_stopped.connect(self._on_stopped)

    @property
    def summary(self) -> str:
        if self.error:
            return "Server · error"
        n = len(self.clients)
        text = f"Server · {n} client{'s' if n != 1 else ''}"
        return f"{text} · copying {self.copying}" if self.copying else text

    @property
    def copying(self) -> int:
        """Files the clients still have to send."""
        return sum(c.copying for c in self.clients.values())

    @property
    def details(self) -> str:
        if self.error:
            return self.error
        if not self.clients:
            return "Waiting for clients…"
        lines = []
        for c in sorted(self.clients.values(), key=lambda c: c.label):
            state = "recording" if c.recording else ("ready" if c.cameras else "no cameras selected")
            line = f"{c.label} ({c.address}): {c.cameras} camera{'s' if c.cameras != 1 else ''}, {state}"
            if c.copying:
                line += f", {c.copying} file{'s' if c.copying != 1 else ''} to copy"
            if c.error:
                line += f" ⚠ {c.error}"
            lines.append(line)
        return "\n".join(lines)

    def _send_beacon(self):
        beacon = json.dumps({"magic": MAGIC, "protocol": PROTOCOL, "name": host_name(),
                             "port": CONTROL_PORT}).encode()
        # Each interface's own broadcast address, since 255.255.255.255 only leaves through
        # one adapter on PCs with several networks.
        targets = {QHostAddress(QHostAddress.SpecialAddress.Broadcast).toString()}
        for iface in QNetworkInterface.allInterfaces():
            flags = iface.flags()
            if not (flags & QNetworkInterface.InterfaceFlag.IsUp) or flags & QNetworkInterface.InterfaceFlag.IsLoopBack:
                continue
            for entry in iface.addressEntries():
                b = entry.broadcast()
                if not b.isNull() and b.protocol() == QAbstractSocket.NetworkLayerProtocol.IPv4Protocol:
                    targets.add(b.toString())
        for t in targets:
            self._udp.writeDatagram(beacon, QHostAddress(t), DISCOVERY_PORT)

    def _on_new_connection(self):
        while self._tcp.hasPendingConnections():
            sock = self._tcp.nextPendingConnection()
            self.clients[sock] = ClientInfo(address=_ip(sock.peerAddress()), last_seen=time.monotonic())
            self._readers[sock] = _LineReader()
            sock.readyRead.connect(lambda s=sock: self._on_read(s))
            sock.disconnected.connect(lambda s=sock: self._drop(s))
            self._update_peers()
            sock.write(_encode({"type": "hello", "name": host_name(), "protocol": PROTOCOL,
                                "copy_port": file_copy.COPY_PORT if self.receiver else 0}))
        self.changed.emit()

    def _update_peers(self):
        if self.receiver is not None:
            self.receiver.set_peers(c.address for c in self.clients.values())

    def _session_folder(self, session: str) -> Path:
        return self._session_dirs.get(session) or self.manager.output_dir / session

    def _on_file_received(self, path: str):
        self.manager.last_session_dir = Path(path).parent.parent
        self.changed.emit()

    def _on_read(self, sock):
        info = self.clients.get(sock)
        if info is None:
            return
        for msg in self._readers[sock].feed(bytes(sock.readAll())):
            info.last_seen = time.monotonic()
            if msg.get("type") == "status":
                info.name = str(msg.get("name") or "")
                info.recording = bool(msg.get("recording"))
                info.cameras = int(msg.get("cameras") or 0)
                info.error = msg.get("error") or None
                info.copying = int(msg.get("copying") or 0)
        self.changed.emit()

    def _drop(self, sock):
        if self.clients.pop(sock, None) is not None:
            self._readers.pop(sock, None)
            self._update_peers()
            try:
                sock.deleteLater()
                self.changed.emit()
            except RuntimeError:  # the app is quitting: already deleted along with the server
                pass

    def _ping(self):
        now = time.monotonic()
        for sock, info in list(self.clients.items()):
            if now - info.last_seen > TIMEOUT_S:
                sock.abort()
                self._drop(sock)
            else:
                sock.write(_encode({"type": "ping"}))

    def _broadcast(self, message: dict):
        data = _encode(message)
        for sock in self.clients:
            sock.write(data)
            sock.flush()

    def _on_started(self, session: str):
        self._session_dirs[session] = self.manager.output_dir / session  # it may be changed later
        self._broadcast({"type": "start", "session": session})

    def _on_stopped(self):
        self._broadcast({"type": "stop"})

    def close(self):
        self.manager.recording_started.disconnect(self._on_started)
        self.manager.recording_stopped.disconnect(self._on_stopped)
        self._beacon_timer.stop()
        self._ping_timer.stop()
        socks = list(self.clients)
        self.clients.clear()
        self._readers.clear()
        for sock in socks:
            sock.disconnectFromHost()
        if self.receiver is not None:
            self.receiver.close()
        self._tcp.close()
        self._udp.close()


# MARK: - Client

class SyncClient(QObject):
    changed = Signal()

    def __init__(self, manager: CameraManager, server_host: str = "", pending=()):
        """`pending`: files an earlier client didn't get to send."""
        super().__init__()
        self.manager = manager
        self.server_host = server_host.strip()  # empty: find the server automatically
        self.server_name: Optional[str] = None
        self._server_address: Optional[str] = None
        self._last_error: Optional[str] = None
        self._last_status: Optional[dict] = None
        self._last_heard = 0.0
        self._reader = _LineReader()
        self._copy_port = 0  # where the server wants files, 0 if it doesn't
        self._sessions: set = set()  # started by the server, so their files are copied
        self.sender = FileSender(host_name(), lambda: manager.is_recording, pending)
        self.sender.changed.connect(self._on_copy_changed)

        self._sock = QTcpSocket(self)
        self._sock.connected.connect(self._on_connected)
        self._sock.disconnected.connect(self._on_disconnected)
        self._sock.readyRead.connect(self._on_read)
        self._sock.errorOccurred.connect(lambda _: self.changed.emit())

        self._udp = QUdpSocket(self)
        if not self.server_host:
            self._udp.bind(QHostAddress.SpecialAddress.AnyIPv4, DISCOVERY_PORT,
                           QUdpSocket.BindFlag.ShareAddress | QUdpSocket.BindFlag.ReuseAddressHint)
            self._udp.readyRead.connect(self._on_beacon)

        self._timer = QTimer(self, interval=PING_INTERVAL_MS, timeout=self._check)
        self._timer.start()
        if self.server_host:
            self._connect(self.server_host, CONTROL_PORT)

        manager.changed.connect(self._send_status)
        manager.error.connect(self._on_error)
        manager.file_ready.connect(self._on_file_ready)

    @property
    def connected(self) -> bool:
        return self._sock.state() == QAbstractSocket.SocketState.ConnectedState

    @property
    def summary(self) -> str:
        if self.connected:
            text = f"Client · {self.server_name or self._server_address}"
            n = len(self.sender.pending)
            return f"{text} · copying {n} ({self.sender.progress:.0%})" if n else text
        return "Client · searching…" if not self.server_host else "Client · connecting…"

    @property
    def details(self) -> str:
        if self.connected:
            text = (f"Connected to {self.server_name or ''} ({self._server_address}).\n"
                    "Recording starts and stops with the server.")
            if self._copy_port:
                text += "\nRecordings are then copied to the server."
            if self.sender.error:
                text += f"\n⚠ Not copied yet: {self.sender.error}"
            return text
        if self.server_host:
            return f"Trying to reach {self.server_host}:{CONTROL_PORT}…"
        return "Looking for a server on the local network…"

    def _connect(self, host: str, port: int):
        if self._sock.state() != QAbstractSocket.SocketState.UnconnectedState:
            return
        self._server_address = host
        self._reader = _LineReader()
        self._sock.connectToHost(host, port)
        self.changed.emit()

    def _on_beacon(self):
        while self._udp.hasPendingDatagrams():
            dg = self._udp.receiveDatagram()
            try:
                beacon = json.loads(bytes(dg.data()))
            except ValueError:
                continue
            if not isinstance(beacon, dict) or beacon.get("magic") != MAGIC:
                continue
            if beacon.get("protocol") != PROTOCOL:
                continue
            host = _ip(dg.senderAddress())
            self.server_name = beacon.get("name")
            self._connect(host, int(beacon.get("port") or CONTROL_PORT))

    def _on_connected(self):
        self._last_heard = time.monotonic()
        self._last_status = None
        self._send_status()
        self.changed.emit()

    def _on_disconnected(self):
        self.sender.set_target(None)
        self.changed.emit()

    def _on_read(self):
        self._last_heard = time.monotonic()
        for msg in self._reader.feed(bytes(self._sock.readAll())):
            kind = msg.get("type")
            if kind == "hello":
                self.server_name = msg.get("name") or self.server_name
                self._copy_port = int(msg.get("copy_port") or 0)
                self.sender.set_target((_ip(self._sock.peerAddress()), self._copy_port)
                                       if self._copy_port else None)
                self.changed.emit()
            elif kind == "start":
                self._last_error = None
                if not self.manager.is_recording:
                    if self.manager.selected_ids:
                        session = str(msg.get("session") or "")
                        if is_safe_name(session):
                            self._sessions.add(session)
                            self.manager.start_recording(session=session)
                    else:
                        self._last_error = "no cameras selected"
                self._send_status(force=True)
            elif kind == "stop":
                self.manager.stop_recording()
                self._send_status(force=True)
            elif kind == "ping":
                self._send_status(force=True)

    def _on_error(self, message: str):
        self._last_error = message.splitlines()[0] if message else None
        self._send_status(force=True)

    def _on_file_ready(self, path: str):
        session = Path(path).parent.name
        if self._copy_port and session in self._sessions:
            self.sender.add(path, session)

    def _on_copy_changed(self):
        self._send_status()
        self.changed.emit()

    def _send_status(self, force: bool = False):
        if not self.connected:
            return
        status = {"type": "status", "name": host_name(), "recording": self.manager.is_recording,
                  "cameras": len(self.manager.selected_ids), "copying": len(self.sender.pending),
                  "error": self._last_error or self.sender.error}
        if force or status != self._last_status:
            self._last_status = status
            self._sock.write(_encode(status))

    def _check(self):
        """Drops a silent server (e.g. switched off) and retries a manual address."""
        state = self._sock.state()
        if state == QAbstractSocket.SocketState.ConnectedState:
            if time.monotonic() - self._last_heard > TIMEOUT_S:
                self._sock.abort()
                self.changed.emit()
        elif state == QAbstractSocket.SocketState.UnconnectedState and self.server_host:
            self._connect(self.server_host, CONTROL_PORT)

    def close(self):
        self.manager.changed.disconnect(self._send_status)
        self.manager.error.disconnect(self._on_error)
        self.manager.file_ready.disconnect(self._on_file_ready)
        self.sender.close()
        self._timer.stop()
        self._sock.abort()
        self._udp.close()
