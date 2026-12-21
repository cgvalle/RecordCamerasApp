import sys
from pathlib import Path

from PySide6.QtGui import QIcon
from PySide6.QtWidgets import QApplication

from recordcameras.ui import MainWindow


def main() -> int:
    if len(sys.argv) == 3 and sys.argv[1] == "--self-test":
        from recordcameras.self_test import self_test
        return self_test(sys.argv[2])
    app = QApplication(sys.argv)
    app.setApplicationName("Record Cameras")
    app.setWindowIcon(QIcon(str(Path(__file__).with_name("icon.png"))))
    window = MainWindow()
    window.resize(1200, 720)
    window.show()
    window.manager.refresh()
    return app.exec()


if __name__ == "__main__":
    sys.exit(main())
