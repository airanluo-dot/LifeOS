#!/usr/bin/env python3
"""Render the original vector source to the native macOS icon catalog. Requires Inkscape."""
from pathlib import Path
import json
import subprocess

root = Path(__file__).resolve().parent.parent
assets = root / "App/Assets.xcassets"
icon = assets / "AppIcon.appiconset"
icon.mkdir(parents=True, exist_ok=True)
info = {"author": "xcode", "version": 1}
entries = []
for size in (16,32,128,256,512):
    for scale in (1,2):
        name = f"Icon-{size}@{scale}x.png"
        subprocess.run(["inkscape", str(root / "Design/LifeOS.svg"), "-w", str(size * scale),
                        "-o", str(icon / name)],check=True)
        entries.append({"filename": name, "idiom":"mac","scale":f"{scale}x","size":f"{size}x{size}"})
(assets / "Contents.json").write_text(json.dumps({"info":info}, indent=2) + "\n")
(icon / "Contents.json").write_text(json.dumps({"images":entries,"info":info}, indent=2) + "\n")
