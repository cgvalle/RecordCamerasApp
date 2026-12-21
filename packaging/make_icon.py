"""Draw the RecordCameras icon and write it in the formats the builds need:

  RecordCamerasApp/Assets.xcassets/AppIcon.appiconset/icon_*.png   macOS app (Xcode)
  packaging/icon.ico                                               Windows executable
  recordcameras/icon.png                                           window icon at run time (Python app)

The picture: four camera views, one colour each, sharing a single record button.

Run:   uv run --with PySide6-Essentials python packaging/make_icon.py
"""
import os
import struct
import sys

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
from PySide6.QtCore import QBuffer, QByteArray, QIODevice, QPointF, QRectF, Qt  # noqa: E402
from PySide6.QtGui import (  # noqa: E402
    QColor, QGuiApplication, QImage, QLinearGradient, QPainter, QPainterPath, QPen,
)

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
APPICONSET = os.path.join(ROOT, "RecordCamerasApp", "Assets.xcassets", "AppIcon.appiconset")
VIEWS = [  # (column, row, colour)
    (0, 0, "#4e79a7"),
    (1, 0, "#f28e2b"),
    (0, 1, "#59a14f"),
    (1, 1, "#b07aa1"),
]


def draw(size, inset):
    """The icon as a size x size image; `inset` is the transparent margin as a fraction of size."""
    img = QImage(size, size, QImage.Format_ARGB32_Premultiplied)
    img.fill(Qt.transparent)
    p = QPainter(img)
    p.setRenderHint(QPainter.Antialiasing)
    o, s = size * inset, size * (1 - 2 * inset)  # origin and side of the rounded square
    detailed = size >= 64  # small icons: bigger tiles and button, no camera symbols

    # rounded square, dark, lit slightly from the top
    shape = QPainterPath()
    shape.addRoundedRect(QRectF(o, o, s, s), s * 0.225, s * 0.225)
    bg = QLinearGradient(0, o, 0, o + s)
    bg.setColorAt(0, QColor("#38414e"))
    bg.setColorAt(1, QColor("#13171c"))
    p.fillPath(shape, bg)
    if detailed:
        p.setPen(QPen(QColor(255, 255, 255, 30), max(s * 0.006, 1)))
        p.drawPath(shape)

    margin, gap = (0.12, 0.04) if detailed else (0.1, 0.05)
    side = (1 - 2 * margin - gap) / 2
    for col, row, color in VIEWS:
        x, y = o + (margin + col * (side + gap)) * s, o + (margin + row * (side + gap)) * s
        rect = QRectF(x, y, side * s, side * s)
        g = QLinearGradient(0, rect.top(), 0, rect.bottom())
        g.setColorAt(0, QColor(color).lighter(118))
        g.setColorAt(1, QColor(color).darker(110))
        tile = QPainterPath()
        tile.addRoundedRect(rect, side * s * 0.2, side * s * 0.2)
        p.fillPath(tile, g)
        if detailed:
            # video camera, moved towards the outer corner, clear of the record button
            cx = rect.center().x() + (0.035 if col else -0.035) * s
            cy = rect.center().y() + (0.055 if row else -0.055) * s
            w, h = 0.125 * s, 0.105 * s  # camera body
            left = cx - 0.095 * s
            camera = QPainterPath()
            camera.setFillRule(Qt.WindingFill)
            camera.addRoundedRect(QRectF(left, cy - h / 2, w, h), h * 0.22, h * 0.22)
            lens = QPainterPath()
            lens.moveTo(left + w + 0.012 * s, cy - h * 0.12)
            lens.lineTo(left + w + 0.062 * s, cy - h * 0.42)
            lens.lineTo(left + w + 0.062 * s, cy + h * 0.42)
            lens.lineTo(left + w + 0.012 * s, cy + h * 0.12)
            lens.closeSubpath()
            camera.addPath(lens)
            p.fillPath(camera, QColor(255, 255, 255, 235))

    # record button over the point where the four views meet
    centre = QPointF(o + s / 2, o + s / 2)
    p.setPen(Qt.NoPen)
    rings = [(0.165, "#1c2229"), (0.137, "#ffffff"), (0.108, "#ff4d4d")] if detailed else \
            [(0.27, "#1c2229"), (0.2, "#ff4d4d")]
    for radius, color in rings:
        p.setBrush(QColor(color))
        p.drawEllipse(centre, radius * s, radius * s)
    p.end()
    return img


def png_bytes(img):
    data = QByteArray()
    buf = QBuffer(data)
    buf.open(QIODevice.WriteOnly)
    img.save(buf, "PNG")
    return bytes(data)


def write_ico(path, sizes, inset):
    """A Windows .ico holding one PNG per size (supported since Windows Vista)."""
    images = [png_bytes(draw(n, inset)) for n in sizes]
    offset = 6 + 16 * len(sizes)
    out = struct.pack("<HHH", 0, 1, len(sizes))
    for n, data in zip(sizes, images):
        out += struct.pack("<BBBBHHII", n % 256, n % 256, 0, 0, 1, 32, len(data), offset)
        offset += len(data)
    with open(path, "wb") as f:
        f.write(out + b"".join(images))


def save(img, path):
    if not img.save(path):
        sys.exit(f"could not write {path}")


def main():
    app = QGuiApplication(sys.argv)  # noqa: F841 (must stay alive while painting)
    # macOS icons leave a margin around the rounded square; Windows and Linux icons fill the canvas
    write_ico(os.path.join(HERE, "icon.ico"), (16, 24, 32, 48, 64, 128, 256), inset=0.03)
    save(draw(512, 0.03), os.path.join(ROOT, "recordcameras", "icon.png"))
    for n in (16, 32, 64, 128, 256, 512, 1024):
        save(draw(n, 0.1), os.path.join(APPICONSET, f"icon_{n}.png"))
    print("icons written")


if __name__ == "__main__":
    main()
