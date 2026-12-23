#!/usr/bin/env python3
"""Fake scanner with a loaded feeder, for trying the driver with macOS but no hardware.
usage: fake_scanner.py [captured-page.jpg ...]     (prints its port)"""
import sys, time
from test_driver import FakeScanner
pages = [open(f, 'rb').read() for f in sys.argv[1:]]
s = FakeScanner(feeder=0x80, pages=len(pages) or 3); s.replay = pages
print(s.port, flush=True)
while True: time.sleep(60)
