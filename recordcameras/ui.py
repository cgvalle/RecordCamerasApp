"""Main window: camera list, live preview grid, per-camera settings and record controls."""
from __future__ import annotations

import sys
from pathlib import Path
from typing import Optional

from PySide6.QtCore import QPoint, QRectF, QSettings, Qt, QTimer
from PySide6.QtGui import QColor, QFont, QKeySequence, QPainter, QPainterPath, QPalette, QPen, QShortcut
from PySide6.QtWidgets import (
    QButtonGroup, QCheckBox, QComboBox, QDialog, QDialogButtonBox, QFileDialog, QLineEdit,
    QRadioButton, QFormLayout, QFrame, QGroupBox, QHBoxLayout, QLabel,
    QMainWindow, QMessageBox, QPushButton, QScrollArea, QSizePolicy, QSlider, QSplitter,
    QStackedWidget, QToolButton, QVBoxLayout, QWidget,
)

from .camera_manager import CameraManager, CameraRecorder
from .file_copy import COPY_PORT
from .sync import CONTROL_PORT, DISCOVERY_PORT, SyncClient, SyncServer
from .models import (
    EXPOSURE_LABELS, FOCUS_LABELS, WHITE_BALANCE_LABELS, CameraDevice, available_codecs,
    codec_label, fps_label,
)

OVERLAY_STYLE = (
    "background-color: rgba(30, 30, 30, 170); color: white; border: none;"
    "border-radius: 6px; padding: 3px 8px;"
)
REVEAL_LABEL = {"win32": "Show in Explorer", "darwin": "Show in Finder"}.get(sys.platform, "Open Folder")


def _small(widget: QWidget, delta: float = -1.5) -> QWidget:
    f = widget.font()
    f.setPointSizeF(max(6.0, f.pointSizeF() + delta))
    widget.setFont(f)
    return widget


def _secondary(widget: QWidget) -> QWidget:
    pal = widget.palette()
    pal.setColor(QPalette.ColorRole.WindowText, pal.color(QPalette.ColorRole.PlaceholderText))
    widget.setPalette(pal)
    return widget


# MARK: - Sidebar

class CameraRow(QFrame):
    def __init__(self, camera: CameraDevice, selected: bool, disabled: bool, on_click):
        super().__init__()
        self._on_click = on_click
        self.setCursor(Qt.CursorShape.PointingHandCursor)
        self.setEnabled(not disabled)

        icon = QLabel("●" if selected else "○")
        icon.setFixedWidth(20)
        f = icon.font()
        f.setPointSizeF(f.pointSizeF() + 3)
        icon.setFont(f)
        if selected:
            icon.setStyleSheet(f"color: {self.palette().color(QPalette.ColorRole.Highlight).name()};")
        else:
            _secondary(icon)

        name = QLabel(camera.name)
        if selected:
            bold = name.font()
            bold.setBold(True)
            name.setFont(bold)
        if camera.mic is not None:
            sub = QLabel(f"🎤 {camera.mic_name}")
            sub.setToolTip("Sound is recorded from this camera's microphone")
        else:
            sub = QLabel(camera.id)
            sub.setToolTip(camera.id)
        _secondary(_small(sub, -2))
        sub.setMaximumWidth(220)
        sub.setText(sub.fontMetrics().elidedText(sub.text(), Qt.TextElideMode.ElideMiddle, 200))

        text = QVBoxLayout()
        text.setSpacing(1)
        text.addWidget(name)
        text.addWidget(sub)
        row = QHBoxLayout(self)
        row.setContentsMargins(8, 5, 8, 5)
        row.addWidget(icon, 0, Qt.AlignmentFlag.AlignTop)
        row.addLayout(text, 1)

    def mouseReleaseEvent(self, event):
        if event.button() == Qt.MouseButton.LeftButton and self.rect().contains(event.position().toPoint()):
            self._on_click()


class Sidebar(QWidget):
    def __init__(self, manager: CameraManager):
        super().__init__()
        self.manager = manager
        self.setMinimumWidth(200)
        self.setMaximumWidth(320)

        title = QLabel("Cameras")
        _secondary(title)
        bold = title.font()
        bold.setBold(True)
        title.setFont(bold)
        refresh = QToolButton()
        refresh.setText("⟳")
        refresh.setToolTip("Refresh camera list")
        refresh.setAutoRaise(True)
        refresh.clicked.connect(manager.refresh)
        header = QHBoxLayout()
        header.setContentsMargins(10, 8, 6, 4)
        header.addWidget(title)
        header.addStretch()
        header.addWidget(refresh)

        self._rows = QVBoxLayout()
        self._rows.setContentsMargins(2, 0, 2, 0)
        self._rows.setSpacing(0)
        holder = QWidget()
        holder_layout = QVBoxLayout(holder)
        holder_layout.setContentsMargins(0, 0, 0, 0)
        holder_layout.addLayout(self._rows)
        holder_layout.addStretch()
        scroll = QScrollArea()
        scroll.setWidget(holder)
        scroll.setWidgetResizable(True)
        scroll.setFrameShape(QFrame.Shape.NoFrame)

        layout = QVBoxLayout(self)
        layout.setContentsMargins(0, 0, 0, 0)
        layout.addLayout(header)
        layout.addWidget(scroll)

    def rebuild(self):
        while self._rows.count():
            w = self._rows.takeAt(0).widget()
            if w is not None:
                w.deleteLater()
        m = self.manager
        for cam in m.cameras:
            self._rows.addWidget(CameraRow(cam, cam.id in m.selected_ids, m.is_recording,
                                           lambda c=cam: m.toggle(c)))
        if not m.cameras:
            empty = QLabel("No cameras found")
            _secondary(_small(empty))
            empty.setContentsMargins(10, 4, 4, 4)
            self._rows.addWidget(empty)


# MARK: - Preview card

class PreviewCard(QWidget):
    RADIUS = 8

    def __init__(self, manager: CameraManager, camera: CameraDevice, recorder: CameraRecorder):
        super().__init__()
        self.manager, self.camera, self.recorder = manager, camera, recorder
        self._frame = None
        self._popup: Optional[SettingsPopup] = None
        recorder.sink.videoFrameChanged.connect(self._on_frame)
        recorder.changed.connect(self.refresh)

        # Top left: rotate + settings
        self.rotate_btn = QPushButton()
        self.rotate_btn.setToolTip("Rotate this camera's video 90° clockwise")
        self.rotate_btn.clicked.connect(lambda: manager.rotate(camera))
        self.settings_btn = QPushButton("⚙ Settings")
        self.settings_btn.setToolTip("Resolution, frame rate, codec, focus, exposure and white balance")
        self.settings_btn.clicked.connect(self._show_settings)
        self.buttons = QWidget(self)
        bl = QHBoxLayout(self.buttons)
        bl.setContentsMargins(0, 0, 0, 0)
        bl.setSpacing(6)
        for b in (self.rotate_btn, self.settings_btn):
            b.setStyleSheet(OVERLAY_STYLE)
            b.setCursor(Qt.CursorShape.PointingHandCursor)
            _small(b)
            bl.addWidget(b)

        # Bottom left: recording dot, name, mic, format
        self.info = QLabel(self)
        self.info.setStyleSheet(OVERLAY_STYLE)
        self.info.setTextFormat(Qt.TextFormat.RichText)
        _small(self.info)

        # Top right: error
        self.warning = QLabel("⚠", self)
        self.warning.setStyleSheet("color: #ffcc00; background: transparent;")
        f = self.warning.font()
        f.setPointSizeF(f.pointSizeF() + 4)
        self.warning.setFont(f)

        self.refresh()

    @property
    def aspect(self) -> float:
        a = self.recorder.settings.mode.aspect
        return a if self.recorder.rotation % 180 == 0 else 1 / a

    def _on_frame(self, frame):
        self._frame = frame
        self.update()

    def refresh(self):
        r, can_edit = self.recorder, not self.manager.is_recording
        self.rotate_btn.setText("⟳ Rotate" if r.rotation == 0 else f"⟳ {r.rotation}°")
        for b in (self.rotate_btn, self.settings_btn):
            b.setEnabled(can_edit)

        s = r.settings
        dot = "<span style='color:#ff3b30'>●</span> " if r.is_recording else ""
        mic = "🎤" if r.has_audio else "<span style='color:rgba(255,255,255,0.45)'>🔇</span>"
        fmt = f"<span style='color:rgba(255,255,255,0.7)'>{s.mode.width}×{s.mode.height} · {fps_label(s.fps)}</span>"
        name = self.camera.name.replace("&", "&amp;").replace("<", "&lt;")
        self.info.setText(f"{dot}{name}&nbsp;&nbsp;{mic}&nbsp;&nbsp;{fmt}")
        if r.has_audio:
            self.info.setToolTip(f"Recording sound from {self.camera.mic_name}")
        else:
            self.info.setToolTip(r.audio_note or "This camera has no microphone — video only")

        self.warning.setVisible(r.error_message is not None)
        self.warning.setToolTip(r.error_message or "")
        self._place_overlays()
        self.update()

    def _place_overlays(self):
        m = 8
        self.buttons.adjustSize()
        self.buttons.move(m, m)
        self.info.adjustSize()
        self.info.setMaximumWidth(max(40, self.width() - 2 * m))
        self.info.move(m, self.height() - self.info.height() - m)
        self.warning.adjustSize()
        self.warning.move(self.width() - self.warning.width() - m, m)

    def resizeEvent(self, event):
        self._place_overlays()

    def paintEvent(self, event):
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        p.setRenderHint(QPainter.RenderHint.SmoothPixmapTransform)
        rect = QRectF(self.rect())
        clip = QPainterPath()
        clip.addRoundedRect(rect, self.RADIUS, self.RADIUS)
        p.setClipPath(clip)
        p.fillRect(rect, Qt.GlobalColor.black)

        frame = self._frame
        if frame is not None and frame.isValid():
            img = frame.toImage()
            if not img.isNull():
                rot = self.recorder.rotation
                w, h = rect.width(), rect.height()
                tw, th = (w, h) if rot % 180 == 0 else (h, w)
                # Aspect fill: crop the source to the target's aspect ratio.
                src_w, src_h = img.width(), img.height()
                if src_w / src_h > tw / th:
                    cw, ch = src_h * tw / th, src_h
                else:
                    cw, ch = src_w, src_w * th / tw
                source = QRectF((src_w - cw) / 2, (src_h - ch) / 2, cw, ch)
                p.save()
                p.translate(w / 2, h / 2)
                p.rotate(rot)
                p.drawImage(QRectF(-tw / 2, -th / 2, tw, th), img, source)
                p.restore()

        if self.recorder.is_recording:
            p.setClipping(False)
            p.setPen(QPen(QColor("#ff3b30"), 2))
            p.drawRoundedRect(rect.adjusted(1, 1, -1, -1), self.RADIUS, self.RADIUS)

    def _show_settings(self):
        if self._popup is None:
            self._popup = SettingsPopup(self.manager, self.camera, self.recorder, self)
        self._popup.rebuild()
        self._popup.move(self.settings_btn.mapToGlobal(QPoint(0, self.settings_btn.height() + 4)))
        self._popup.show()


# MARK: - Camera settings

class SettingsPopup(QFrame):
    def __init__(self, manager: CameraManager, camera: CameraDevice, recorder: CameraRecorder, parent):
        super().__init__(parent, Qt.WindowType.Popup)
        self.manager, self.camera, self.recorder = manager, camera, recorder
        self.setFrameShape(QFrame.Shape.StyledPanel)
        self.setFixedWidth(360)
        self._layout = QVBoxLayout(self)
        self._content: Optional[QWidget] = None
        self._pending = False
        recorder.changed.connect(self._schedule_rebuild)

    def _schedule_rebuild(self):
        # Deferred: a combo box's own signal must not delete that combo box.
        if self.isVisible() and not self._pending:
            self._pending = True
            QTimer.singleShot(0, self.rebuild)

    def _update(self, **changes):
        self.manager.update_settings(self.camera, **changes)

    def rebuild(self):
        self._pending = False
        if self._content is not None:
            self._layout.removeWidget(self._content)
            self._content.deleteLater()
        self._content = QWidget()
        col = QVBoxLayout(self._content)
        col.setContentsMargins(0, 0, 0, 0)
        col.addWidget(self._video_section())
        col.addWidget(self._image_section())
        self._layout.addWidget(self._content)
        self.adjustSize()

    @staticmethod
    def _combo(items, current, on_pick) -> QComboBox:
        """items: list of (label, value)."""
        box = QComboBox()
        values = [v for _, v in items]
        for label, _ in items:
            box.addItem(label)
        if current in values:
            box.setCurrentIndex(values.index(current))
        box.currentIndexChanged.connect(lambda i: on_pick(values[i]) if 0 <= i < len(values) else None)
        return box

    def _video_section(self) -> QGroupBox:
        r, s = self.recorder, self.recorder.settings
        group = QGroupBox("Video")
        form = QFormLayout(group)
        form.addRow("Resolution", self._combo([(m.label, m) for m in r.modes], s.mode,
                                               lambda m: self._update(mode=m)))
        form.addRow("Frame rate", self._combo([(fps_label(f), f) for f in r.frame_rates(s.mode)], s.fps,
                                               lambda f: self._update(fps=f)))
        codecs = available_codecs()
        if len(codecs) > 1:
            form.addRow("Codec", self._combo([(codec_label(c), c) for c in codecs], s.codec,
                                              lambda c: self._update(codec=c)))
        return group

    def _image_section(self) -> QGroupBox:
        r, s = self.recorder, self.recorder.settings
        group = QGroupBox("Image")
        form = QFormLayout(group)
        manual = r.control.controls if r.control is not None else []
        for ctrl in manual:
            self._add_manual_control(form, ctrl)

        names = {c.title for c in manual}
        has_modes = False
        if "Focus" not in names and len(r.focus_modes) > 1:
            has_modes = True
            form.addRow("Focus", self._combo([(FOCUS_LABELS.get(m, str(m)), m) for m in r.focus_modes],
                                              s.focus, lambda m: self._update(focus=m)))
        if "Exposure" not in names and len(r.exposure_modes) > 1:
            has_modes = True
            form.addRow("Exposure", self._combo([(EXPOSURE_LABELS.get(m, str(m)), m) for m in r.exposure_modes],
                                                 s.exposure, lambda m: self._update(exposure=m)))
        if "White balance" not in names and len(r.white_balance_modes) > 1:
            has_modes = True
            form.addRow("White balance",
                        self._combo([(WHITE_BALANCE_LABELS.get(m, str(m)), m) for m in r.white_balance_modes],
                                    s.white_balance, lambda m: self._update(white_balance=m)))

        if not manual and not has_modes:
            note = QLabel("This camera doesn't let apps change focus, exposure or white balance.")
        else:
            note = QLabel("Manual focus, exposure and white balance stay set in the camera "
                          "until it is unplugged.")
        note.setWordWrap(True)
        _secondary(_small(note))
        form.addRow(note)
        return group

    def _add_manual_control(self, form: QFormLayout, ctrl):
        value, auto = ctrl.read()
        value = ctrl.range.default if value is None else value
        auto = bool(auto)

        slider = QSlider(Qt.Orientation.Horizontal)
        slider.setRange(ctrl.range.min, ctrl.range.max)
        slider.setSingleStep(ctrl.range.step)
        slider.setPageStep(ctrl.range.step * 10)
        slider.setValue(value)
        slider.setToolTip(ctrl.help)
        value_label = QLabel(ctrl.label(value))
        value_label.setFixedWidth(64)
        value_label.setAlignment(Qt.AlignmentFlag.AlignRight | Qt.AlignmentFlag.AlignVCenter)
        f = QFont(value_label.font())
        f.setStyleHint(QFont.StyleHint.Monospace)
        value_label.setFont(f)

        check: Optional[QCheckBox] = None
        if ctrl.supports_auto:
            check = QCheckBox()
            check.setChecked(auto)
            form.addRow(ctrl.auto_title, check)

        def dim(is_auto: bool):
            if is_auto:
                _secondary(value_label)
            else:
                value_label.setPalette(self.palette())

        def on_slide(v):
            sent = ctrl.set_value(v)
            value_label.setText(ctrl.label(sent))
            if check is not None and check.isChecked():
                check.blockSignals(True)
                check.setChecked(False)
                check.blockSignals(False)
            dim(False)

        def on_auto(on):
            ctrl.set_auto(on)
            actual, actual_auto = ctrl.read()
            if actual is not None:
                slider.blockSignals(True)
                slider.setValue(actual)
                slider.blockSignals(False)
                value_label.setText(ctrl.label(actual))
            dim(on if actual_auto is None else actual_auto)

        slider.valueChanged.connect(on_slide)
        if check is not None:
            check.toggled.connect(on_auto)
            dim(auto)

        row = QHBoxLayout()
        row.addWidget(slider, 1)
        row.addWidget(value_label)
        form.addRow(ctrl.title, row)


# MARK: - Preview grid

class CardGrid(QWidget):
    SPACING = 8

    def __init__(self, manager: CameraManager):
        super().__init__()
        self.manager = manager
        self.cards: dict = {}

    def sync(self):
        m = self.manager
        wanted = {c.id: c for c in m.selected if c.id in m.recorders}
        for cid in list(self.cards):
            card = self.cards[cid]
            if cid not in wanted or card.recorder is not m.recorders.get(cid):
                self.cards.pop(cid).deleteLater()
        for cid, cam in wanted.items():
            if cid not in self.cards:
                card = PreviewCard(m, cam, m.recorders[cid])
                card.setParent(self)
                card.show()
                self.cards[cid] = card
            else:
                self.cards[cid].refresh()
        self.relayout()

    def _layout(self, aspects: list, width: float, height: float) -> tuple:
        """Picks the column count (up to 4 when every video is vertical, else 3) that
        shows the videos as large as possible, and the cell size."""
        n, sp = len(aspects), self.SPACING
        max_columns = 4 if all(a < 1 for a in aspects) else 3
        best = (1, 0.0, 0.0, -1.0)
        for cols in range(1, min(max_columns, n) + 1):
            rows = (n + cols - 1) // cols
            cell_w = (width - sp * (cols + 1)) / cols
            cell_h = (height - sp * (rows + 1)) / rows
            if cell_w <= 0 or cell_h <= 0:
                continue
            # Total on-screen video area: each card fits its cell at its own aspect ratio.
            area = sum(min(cell_h, cell_w / a) ** 2 * a for a in aspects)
            if area > best[3]:
                best = (cols, cell_w, cell_h, area)
        return best[:3]

    def relayout(self):
        order = [c.id for c in self.manager.selected if c.id in self.cards]
        if not order:
            return
        cards = [self.cards[cid] for cid in order]
        cols, cell_w, cell_h = self._layout([c.aspect for c in cards], self.width(), self.height())
        if cell_w <= 0 or cell_h <= 0:
            return
        sp = self.SPACING
        for i, card in enumerate(cards):
            row, col = divmod(i, cols)
            h = min(cell_h, cell_w / card.aspect)
            w = h * card.aspect
            x = sp + col * (cell_w + sp) + (cell_w - w) / 2
            y = sp + row * (cell_h + sp) + (cell_h - h) / 2
            card.setGeometry(int(x), int(y), int(w), int(h))

    def resizeEvent(self, event):
        self.relayout()


class EmptyState(QWidget):
    def __init__(self):
        super().__init__()
        icon = QLabel("📷")
        f = icon.font()
        f.setPointSize(44)
        icon.setFont(f)
        title = QLabel("No cameras selected")
        f = title.font()
        f.setPointSizeF(f.pointSizeF() + 3)
        title.setFont(f)
        hint = _small(QLabel("Select cameras from the sidebar to see live previews."))
        layout = QVBoxLayout(self)
        layout.addStretch()
        for w in (icon, title, hint):
            _secondary(w)
            layout.addWidget(w, 0, Qt.AlignmentFlag.AlignHCenter)
        layout.addStretch()


# MARK: - Bottom bar

class ElidedLabel(QLabel):
    def __init__(self):
        super().__init__()
        self._full = ""
        self.setSizePolicy(QSizePolicy.Policy.Ignored, QSizePolicy.Policy.Preferred)

    def set_full_text(self, text: str):
        self._full = text
        self.setToolTip(text)
        self._elide()

    def resizeEvent(self, event):
        self._elide()

    def _elide(self):
        self.setText(self.fontMetrics().elidedText(self._full, Qt.TextElideMode.ElideMiddle, self.width()))


class BottomBar(QWidget):
    def __init__(self, manager: CameraManager, pick_folder, open_network, get_sync):
        super().__init__()
        self.manager = manager
        self._get_sync = get_sync
        folder = QToolButton()
        folder.setText("📁")
        folder.setToolTip("Choose output folder")
        folder.setAutoRaise(True)
        folder.clicked.connect(pick_folder)
        self.path = _secondary(_small(ElidedLabel()))
        self.reveal = QPushButton(f"🔍 {REVEAL_LABEL}")
        self.reveal.setFlat(True)
        _small(self.reveal)
        self.reveal.clicked.connect(manager.reveal_last_session)
        self.network = QPushButton()
        self.network.setFlat(True)
        _small(self.network)
        self.network.clicked.connect(open_network)
        self.timer = QLabel()
        self.timer.setStyleSheet("color: #ff3b30; font-weight: 600;")
        self.timer.setFixedWidth(80)
        self.timer.setAlignment(Qt.AlignmentFlag.AlignRight | Qt.AlignmentFlag.AlignVCenter)
        f = QFont(self.timer.font())
        f.setStyleHint(QFont.StyleHint.Monospace)
        f.setFamily("Consolas" if sys.platform == "win32" else "Menlo")
        self.timer.setFont(f)
        self.record = QPushButton()
        self.record.setMinimumSize(110, 34)
        self.record.setToolTip("Start / stop recording (Ctrl+R)")
        self.record.clicked.connect(self.toggle_recording)

        row = QHBoxLayout(self)
        row.setContentsMargins(16, 10, 16, 10)
        row.setSpacing(10)
        row.addWidget(folder)
        row.addWidget(self.path, 1)
        row.addWidget(self.reveal)
        row.addWidget(self.network)
        row.addWidget(self.timer)
        row.addWidget(self.record)

    def _server_with_clients(self) -> bool:
        sync = self._get_sync()
        return isinstance(sync, SyncServer) and bool(sync.clients)

    def toggle_recording(self):
        if self.manager.is_recording:
            self.manager.stop_recording()
        elif self.manager.selected_ids or self._server_with_clients():
            # A server with no cameras of its own can still start its clients.
            self.manager.start_recording(allow_empty=self._server_with_clients())

    def refresh(self):
        m = self.manager
        home = str(Path.home())
        out = str(m.output_dir)
        self.path.set_full_text("~" + out[len(home):] if out.startswith(home) else out)
        self.reveal.setVisible(m.last_session_dir is not None and not m.is_recording)
        self.timer.setVisible(m.is_recording)
        self.update_timer()
        self.record.setEnabled(m.is_recording or bool(m.selected_ids) or self._server_with_clients())
        sync = self._get_sync()
        if sync is None:
            self.network.setText("🖧 Sync off")
            self.network.setToolTip("Start and stop recording on several PCs at once")
        else:
            self.network.setText(f"🖧 {sync.summary}")
            self.network.setToolTip(sync.details)
        accent = "#d70015" if m.is_recording else self.palette().color(QPalette.ColorRole.Highlight).name()
        self.record.setText("■  Stop" if m.is_recording else "●  Record")
        self.record.setStyleSheet(
            f"QPushButton {{ background-color: {accent}; color: white; border: none; border-radius: 6px;"
            f" font-weight: 600; padding: 6px 14px; }}"
            f"QPushButton:disabled {{ background-color: rgba(128,128,128,0.4); }}"
        )

    def update_timer(self):
        t = int(self.manager.elapsed)
        self.timer.setText(f"{t // 3600:02d}:{t % 3600 // 60:02d}:{t % 60:02d}")


# MARK: - Window

class MainWindow(QMainWindow):
    def __init__(self):
        super().__init__()
        self.setWindowTitle("Record Cameras")
        self.setMinimumSize(920, 580)
        self.manager = manager = CameraManager()

        self.sidebar = Sidebar(manager)
        self.grid = CardGrid(manager)
        self.empty = EmptyState()
        self.stack = QStackedWidget()
        self.stack.addWidget(self.empty)
        self.stack.addWidget(self.grid)
        bg = self.palette().color(QPalette.ColorRole.Window).darker(112)
        self.stack.setStyleSheet(f"QStackedWidget {{ background-color: {bg.name()}; }}")
        self.sync = None
        self.bottom = BottomBar(manager, self.pick_output_dir, self.open_network, lambda: self.sync)
        line = QFrame()
        line.setFrameShape(QFrame.Shape.HLine)
        line.setFrameShadow(QFrame.Shadow.Sunken)

        detail = QWidget()
        dl = QVBoxLayout(detail)
        dl.setContentsMargins(0, 0, 0, 0)
        dl.setSpacing(0)
        dl.addWidget(self.stack, 1)
        dl.addWidget(line)
        dl.addWidget(self.bottom)

        splitter = QSplitter()
        splitter.addWidget(self.sidebar)
        splitter.addWidget(detail)
        splitter.setStretchFactor(1, 1)
        splitter.setSizes([240, 900])
        splitter.setCollapsible(1, False)
        self.setCentralWidget(splitter)

        QShortcut(QKeySequence("Ctrl+R"), self, activated=self.bottom.toggle_recording)
        manager.changed.connect(self.refresh)
        manager.tick.connect(self.bottom.update_timer)
        manager.error.connect(self.show_error)
        settings = QSettings("RecordCameras", "RecordCameras")
        self.apply_network(str(settings.value("sync/mode", "off")), str(settings.value("sync/host", "")),
                           str(settings.value("sync/copy", "false")) == "true")
        self.refresh()

    def apply_network(self, mode: str, host: str, copy_files: bool):
        pending = []
        if isinstance(self.sync, SyncClient):
            pending = self.sync.sender.pending
        if self.sync is not None:
            self.sync.close()
            self.sync.deleteLater()
            self.sync = None
        if mode == "server":
            self.sync = SyncServer(self.manager, copy_files)
        elif mode == "client":
            self.sync = SyncClient(self.manager, host, pending)
        if self.sync is not None:
            self.sync.changed.connect(self.bottom.refresh)
            if isinstance(self.sync, SyncServer) and self.sync.error:
                self.show_error(self.sync.error)
        settings = QSettings("RecordCameras", "RecordCameras")
        settings.setValue("sync/mode", mode)
        settings.setValue("sync/host", host)
        settings.setValue("sync/copy", "true" if copy_files else "false")
        self.bottom.refresh()

    def open_network(self):
        if self.manager.is_recording:
            return
        settings = QSettings("RecordCameras", "RecordCameras")
        dialog = NetworkDialog(self, str(settings.value("sync/mode", "off")),
                               str(settings.value("sync/host", "")),
                               str(settings.value("sync/copy", "false")) == "true", self.sync)
        before = dialog.result_values()
        if dialog.exec() == QDialog.DialogCode.Accepted and (dialog.result_values() != before or self.sync_failed()):
            self.apply_network(*dialog.result_values())

    def refresh(self):
        self.sidebar.rebuild()
        self.grid.sync()
        self.stack.setCurrentWidget(self.grid if self.manager.selected_ids else self.empty)
        self.bottom.refresh()

    def show_error(self, message: str):
        QMessageBox.warning(self, "Recording Error", message)

    def pick_output_dir(self):
        path = QFileDialog.getExistingDirectory(self, "Choose Output Folder", str(self.manager.output_dir))
        if path:
            self.manager.output_dir = Path(path)
            self.bottom.refresh()

    def sync_failed(self) -> bool:
        return isinstance(self.sync, SyncServer) and self.sync.error is not None

    def files_to_copy(self) -> int:
        if isinstance(self.sync, SyncClient):
            return len(self.sync.sender.pending)
        return self.sync.copying if self.sync is not None else 0

    def closeEvent(self, event):
        n = self.files_to_copy()
        if n:
            answer = QMessageBox.question(
                self, "Files Not Copied Yet",
                f"{n} recording{'s have' if n != 1 else ' has'} not been copied to the server yet. "
                "The originals stay on the client PCs, but may have to be copied by hand.\n\nQuit anyway?")
            if answer != QMessageBox.StandardButton.Yes:
                event.ignore()
                return
        self.manager.shutdown()  # a server tells its clients to stop too
        if self.sync is not None:
            self.sync.close()
        super().closeEvent(event)


# MARK: - Network sync

class NetworkDialog(QDialog):
    def __init__(self, parent, mode: str, host: str, copy_files: bool, sync):
        super().__init__(parent)
        self.setWindowTitle("Sync Recording")
        self.setMinimumWidth(440)

        intro = QLabel("Start and stop recording on several computers at the same time (Windows, Linux "
                       "and Mac). Choose cameras and settings on each one.")
        intro.setWordWrap(True)

        self.off = QRadioButton("Off: this PC records on its own")
        self.server = QRadioButton("Server: this PC's Record button controls every client")
        self.client = QRadioButton("Client: record when the server does")
        group = QButtonGroup(self)
        for b in (self.off, self.server, self.client):
            group.addButton(b)
        {"server": self.server, "client": self.client}.get(mode, self.off).setChecked(True)

        self.copy = QCheckBox("Copy the clients' recordings to this PC")
        self.copy.setChecked(copy_files)
        self.copy.setToolTip("After each recording, every client sends its videos to a folder with its name\n"
                             "inside this PC's session folder. The clients keep their own copies.")
        self.copy.setEnabled(self.server.isChecked())
        self.server.toggled.connect(self.copy.setEnabled)
        copy_row = QHBoxLayout()
        copy_row.setContentsMargins(24, 0, 0, 0)
        copy_row.addWidget(self.copy)

        self.host = QLineEdit(host)
        self.host.setPlaceholderText("Find automatically")
        host_row = QFormLayout()
        host_row.setContentsMargins(24, 0, 0, 0)
        host_row.addRow("Server address", self.host)
        host_hint = _secondary(_small(QLabel(
            "Leave empty to find the server on the local network. Enter its IP address "
            "if it isn't found (for example on a network that blocks broadcasts).")))
        host_hint.setWordWrap(True)
        host_hint.setContentsMargins(24, 0, 0, 0)
        self.client.toggled.connect(self.host.setEnabled)
        self.host.setEnabled(self.client.isChecked())

        status = QLabel(sync.details if sync is not None else "")
        status.setWordWrap(True)
        status.setVisible(sync is not None)
        firewall = _secondary(_small(QLabel(
            f"Uses UDP port {DISCOVERY_PORT} and TCP ports {CONTROL_PORT} and {COPY_PORT}. "
            "If Windows asks, allow the app on private networks.")))
        firewall.setWordWrap(True)

        buttons = QDialogButtonBox(QDialogButtonBox.StandardButton.Ok | QDialogButtonBox.StandardButton.Cancel)
        buttons.accepted.connect(self.accept)
        buttons.rejected.connect(self.reject)

        layout = QVBoxLayout(self)
        layout.addWidget(intro)
        layout.addSpacing(6)
        layout.addWidget(self.off)
        layout.addWidget(self.server)
        layout.addLayout(copy_row)
        layout.addWidget(self.client)
        layout.addLayout(host_row)
        layout.addWidget(host_hint)
        layout.addSpacing(6)
        layout.addWidget(status)
        layout.addWidget(firewall)
        layout.addWidget(buttons)

    def result_values(self) -> tuple:
        mode = "server" if self.server.isChecked() else "client" if self.client.isChecked() else "off"
        return mode, self.host.text().strip(), self.copy.isChecked()
