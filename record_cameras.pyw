"""Launcher: double-click on Windows (.pyw runs without a console window), or `python record_cameras.pyw`."""
import sys

from recordcameras.__main__ import main

sys.exit(main())
