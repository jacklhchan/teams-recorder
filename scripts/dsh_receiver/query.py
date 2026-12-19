#!/usr/bin/env python3
"""Trusted local chat overlay only. No SSH operation exposes this entry point."""
from pathlib import Path
import runpy

if __name__ == "__main__":
    runpy.run_path(str(Path(__file__).absolute().with_name("receiver.py")))["main"](query=True)
