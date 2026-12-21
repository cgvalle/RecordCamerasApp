"""Copies the clients' recordings to the sync server, when the server asks for it.

The client opens one TCP connection per file to the server's COPY_PORT:
  client → server  {"type": "file", "client", "session", "name", "size"}  (one JSON line)
  server → client  {"type": "ready"}
  client → server  the file's bytes, then {"type": "end", "sha256"}
  server → client  {"type": "done"}
At any point the server may answer {"type": "error", "message"} and hang up.

The server writes to a hidden .part file and renames it once the checksum matches, so a file with
its final name is always complete. The client never deletes its own copy. All of this runs in
worker threads with blocking sockets, so big files don't hold up the window.
"""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import socket
import threading
import time
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Optional

from PySide6.QtCore import QObject, Signal

COPY_PORT = 47822  # TCP: server ← clients' files
CHUNK = 1 << 20
MAX_LINE = 1 << 16
RETRY_S = 5.0
SPARE_DISK = 500 << 20  # leave this much free on the server
EXTENSIONS = {".mp4", ".mov", ".mkv"}
_FORBIDDEN = set('/\\:*?"<>|')


class CopyError(Exception):
    """A problem worth showing to the user as is."""


def is_safe_name(name: str) -> bool:
    """Whether `name`, received from the network, can be used as one file or folder name."""
    return (0 < len(name) <= 120 and name[0] != "." and name[-1] not in ". "
            and not any(c in _FORBIDDEN or ord(c) < 32 for c in name))


def folder_name(name: str) -> str:
    """A computer's name as a folder name."""
    clean = "".join("_" if c in _FORBIDDEN or ord(c) < 32 else c for c in name)[:120].strip(". ")
    return clean or "PC"


def _send(conn: socket.socket, message: dict) -> None:
    conn.sendall((json.dumps(message) + "\n").encode())


def _read(stream) -> dict:
    line = stream.readline(MAX_LINE)
    if not line.endswith(b"\n"):
        raise ConnectionError("the connection was closed")
    message = json.loads(line)
    if not isinstance(message, dict):
        raise ValueError("unexpected message")
    return message


def _hang_up(conn: Optional[socket.socket]) -> None:
    """Closes a socket, waking a thread that is blocked on it."""
    if conn is None:
        return
    try:
        conn.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass
    conn.close()


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(CHUNK):
            h.update(chunk)
    return h.hexdigest()


# MARK: - Server side

class FileReceiver(QObject):
    received = Signal(str)  # path of a complete file

    def __init__(self, session_folder: Callable[[str], Path]):
        """`session_folder` gives the folder for a session name. It's called from worker threads."""
        super().__init__()
        self._session_folder = session_folder
        self._peers: frozenset = frozenset()
        self._connections: dict = {}  # socket → address
        self._lock = threading.Lock()
        self._closed = False
        self._listener = socket.create_server(("0.0.0.0", COPY_PORT))
        self._listener.settimeout(0.3)
        self._thread = threading.Thread(target=self._accept, daemon=True)
        self._thread.start()

    def set_peers(self, addresses) -> None:
        """Only computers connected as sync clients may send files. Hangs up on those that left."""
        with self._lock:
            self._peers = frozenset(addresses)
            gone = [c for c, address in self._connections.items() if address not in self._peers]
        for conn in gone:
            _hang_up(conn)

    def _accept(self) -> None:
        while not self._closed:
            try:
                conn, (address, _) = self._listener.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            with self._lock:
                allowed = address in self._peers and not self._closed
                if allowed:
                    self._connections[conn] = address
            if allowed:
                conn.settimeout(None)  # a client pauses for as long as it's recording
                threading.Thread(target=self._serve, args=(conn,), daemon=True).start()
            else:
                conn.close()

    def _serve(self, conn: socket.socket) -> None:
        try:
            path = self._receive(conn)
            _send(conn, {"type": "done"})
            self.received.emit(str(path))
        except CopyError as e:
            self._refuse(conn, str(e))
        except OSError as e:
            self._refuse(conn, f"the server could not save the file: {e.strerror or e}")
        except (ValueError, KeyError, TypeError):
            self._refuse(conn, "unexpected message")
        except RuntimeError:  # the app is quitting: this object is already deleted
            pass
        finally:
            with self._lock:
                self._connections.pop(conn, None)
            _hang_up(conn)

    @staticmethod
    def _refuse(conn: socket.socket, message: str) -> None:
        try:
            _send(conn, {"type": "error", "message": message})
        except OSError:
            pass

    def _receive(self, conn: socket.socket) -> Path:
        stream = conn.makefile("rb")
        head = _read(stream)
        session, name, size = str(head["session"]), str(head["name"]), int(head["size"])
        if head.get("type") != "file" or size < 0 or not is_safe_name(session) or not is_safe_name(name) \
                or os.path.splitext(name)[1].lower() not in EXTENSIONS:
            raise CopyError("the server refused the file name")
        folder = self._session_folder(session) / folder_name(str(head.get("client") or ""))
        folder.mkdir(parents=True, exist_ok=True)
        if shutil.disk_usage(folder).free < size + SPARE_DISK:
            raise CopyError("not enough disk space on the server")

        part = folder / f".{name}.{uuid.uuid4().hex[:8]}.part"
        try:
            with open(part, "xb") as out:
                _send(conn, {"type": "ready"})
                h, left = hashlib.sha256(), size
                while left:
                    chunk = stream.read(min(CHUNK, left))
                    if not chunk:
                        raise ConnectionError("the connection was closed")
                    out.write(chunk)
                    h.update(chunk)
                    left -= len(chunk)
            if _read(stream).get("sha256") != h.hexdigest():
                raise CopyError("the file was damaged on the way")
            return self._place(part, folder / name, h.hexdigest())
        finally:
            part.unlink(missing_ok=True)

    def _place(self, part: Path, target: Path, digest: str) -> Path:
        """Gives a complete file its final name, never overwriting a different file."""
        with self._lock:
            path, n = target, 2
            while path.exists():
                if path.stat().st_size == part.stat().st_size and _sha256(path) == digest:
                    return path  # sent again because the client missed our "done"
                path = target.with_name(f"{target.stem} ({n}){target.suffix}")
                n += 1
            os.rename(part, path)
            return path

    def close(self) -> None:
        self._closed = True
        self._thread.join(2)  # frees the port for a new server
        self._listener.close()
        with self._lock:
            connections = list(self._connections)
        for conn in connections:
            _hang_up(conn)


# MARK: - Client side

@dataclass(frozen=True)
class PendingFile:
    path: Path
    session: str


class FileSender(QObject):
    """Sends queued files one at a time, and keeps trying until the server has them."""

    changed = Signal()

    def __init__(self, client_name: str, is_paused: Callable[[], bool], pending=()):
        super().__init__()
        self.pending: list = list(pending)
        self.error: Optional[str] = None
        self.progress = 0.0  # of the current file, 0 to 1
        self._client_name = client_name
        self._is_paused = is_paused  # don't compete with a recording for disk and network
        self._target: Optional[tuple] = None
        self._conn: Optional[socket.socket] = None
        self._closed = False
        self._wake = threading.Condition()
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()

    def add(self, path: str, session: str) -> None:
        with self._wake:
            self.pending.append(PendingFile(Path(path), session))
            self._wake.notify()
        self.changed.emit()

    def set_target(self, target: Optional[tuple]) -> None:
        """(host, port) to send to, or None while there's no server that wants files."""
        with self._wake:
            if target == self._target:
                return
            self._target = target
            conn = self._conn
            self._wake.notify()
        _hang_up(conn)

    def _run(self) -> None:
        while True:
            with self._wake:
                while not self._closed and not (self.pending and self._target):
                    self._wake.wait()
                if self._closed:
                    return
                item, target = self.pending[0], self._target
            error = None
            try:
                self._send_file(item, target)
            except FileNotFoundError:
                error = f"{item.path.name} is no longer on this PC"
                self._finish(item)
            except CopyError as e:
                error = f"{item.path.name}: {e}"
            except (OSError, ValueError) as e:
                error = f"{item.path.name}: {getattr(e, 'strerror', None) or e or 'connection lost'}"
            else:
                self._finish(item)
            self.error, self.progress = error, 0.0
            self._notify()
            if error:
                with self._wake:
                    if item in self.pending:  # let the others through meanwhile
                        self.pending.remove(item)
                        self.pending.append(item)
                    if not self._closed:
                        self._wake.wait(RETRY_S)

    def _finish(self, item: PendingFile) -> None:
        with self._wake:
            self.pending.remove(item)

    def _notify(self) -> None:
        try:
            self.changed.emit()
        except RuntimeError:  # the app is quitting: this object is already deleted
            pass

    def _wait_while_paused(self) -> None:
        while self._is_paused() and not self._closed:
            time.sleep(0.2)
        if self._closed:
            raise ConnectionError("closed")

    def _send_file(self, item: PendingFile, target: tuple) -> None:
        self._wait_while_paused()
        with open(item.path, "rb") as f:
            size = os.fstat(f.fileno()).st_size
            conn = socket.create_connection(target, timeout=10)
            with self._wake:
                self._conn = conn
                stale = self._closed or self._target != target
            try:
                if stale:
                    raise ConnectionError("the server left")
                conn.settimeout(60)
                stream = conn.makefile("rb")
                _send(conn, {"type": "file", "client": self._client_name, "session": item.session,
                             "name": item.path.name, "size": size})
                self._expect(stream, "ready")
                h, sent, shown = hashlib.sha256(), 0, 0.0
                while sent < size:
                    self._wait_while_paused()
                    chunk = f.read(min(CHUNK, size - sent))
                    if not chunk:
                        raise CopyError("the file changed while it was being sent")
                    conn.sendall(chunk)
                    h.update(chunk)
                    sent += len(chunk)
                    self.progress = sent / size
                    if time.monotonic() - shown > 0.5:
                        shown = time.monotonic()
                        self._notify()
                _send(conn, {"type": "end", "sha256": h.hexdigest()})
                self._expect(stream, "done")
            finally:
                with self._wake:
                    self._conn = None
                _hang_up(conn)

    @staticmethod
    def _expect(stream, kind: str) -> None:
        answer = _read(stream)
        if answer.get("type") == "error":
            raise CopyError(str(answer.get("message") or "refused by the server"))
        if answer.get("type") != kind:
            raise ValueError("unexpected answer from the server")

    def close(self) -> None:
        with self._wake:
            self._closed = True
            conn = self._conn
            self._wake.notify()
        _hang_up(conn)
        self._thread.join(2)
