"""Build and inspect the two actual Finder objects. Only used on the packaging Mac."""
import filecmp
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import sys
import time

from ds_store import DSStore
from mac_alias import Alias

LOCATIONS = {"LifeOS.app": (164, 196), "Applications": (492, 196)}
BOUNDS = ((140, 110), (656, 388))
ICON_SIZE = 116


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def verify_layout(root, background):
    require(os.readlink(root / "Applications") == "/Applications", "Incorrect drag destination")
    require({p.name for p in root.iterdir() if not p.name.startswith(".")} == set(LOCATIONS),
            "Unexpected visible content")
    require(filecmp.cmp(root / ".background.tiff", background, shallow=False), "Background mismatch")
    with DSStore.open(str(root / ".DS_Store"), "r") as store:
        for name, position in LOCATIONS.items():
            require(store[name]["Iloc"] == position, f"Lost icon position for {name}")
        view = store["."]["icvp"]
        require(store["."]["icvl"][1] == b"icnv" and view["arrangeBy"] == "none", "Incorrect Finder view")
        require(view["iconSize"] == ICON_SIZE and view["backgroundType"] == 2, "Incorrect Finder settings")
        alias = Alias.from_bytes(view["backgroundImageAlias"])
        require(alias.target.filename == ".background.tiff", "Incorrect background reference")
        require(not store["."]["bwsp"]["ShowToolbar"], "Unexpected toolbar")


def verify_app(source, copy):
    require(copy.is_dir() and not copy.is_symlink(), "Expected an application bundle")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(copy)], check=True)
    subprocess.run(["diff", "-qr", str(source), str(copy)], check=True)
    require((copy / "Contents/MacOS/LifeOS").stat().st_mode & stat.S_IXUSR, "Executable bit lost")


def package(source, target, work):
    from dmgbuild import build_dmg

    icon = source / "Contents/Resources/AppIcon.icns"
    background = work / "Install.tiff"
    build_dmg(str(target), "LifeOS", settings={
        "format": "UDZO",
        "filesystem": "HFS+",
        "files": [str(source)],
        "symlinks": {"Applications": "/Applications"},
        "icon_locations": LOCATIONS,
        "icon": str(icon),
        "window_rect": BOUNDS,
        "icon_size": ICON_SIZE,
        "text_size": 14,
        "background": str(background),
        "show_icon_preview": True,
    }, lookForHiDPI=False)
    subprocess.run(["hdiutil", "verify", str(target)], check=True)
    # Let macOS choose a unique mountpoint, even if another LifeOS disk is already open.
    info = plistlib.loads(subprocess.check_output(
        ["hdiutil", "attach", "-readonly", "-noautoopen", "-nobrowse", "-plist", str(target)]))
    mount = next(part for part in info["system-entities"] if part.get("mount-point"))
    root = Path(mount["mount-point"])
    installed = work / "Applications/LifeOS.app"
    try:
        require(os.statvfs(root).f_flag & os.ST_RDONLY, "Install volume must be read-only")
        verify_layout(root, background)
        require(filecmp.cmp(root / ".VolumeIcon.icns", icon, shallow=False), "Incorrect volume icon")
        verify_app(source, root / "LifeOS.app")
        installed.parent.mkdir()
        subprocess.run(["ditto", str(root / "LifeOS.app"), str(installed)], check=True)
        if os.environ.get("GITHUB_ACTIONS") == "true":
            subprocess.run(["xcrun", "swift", "script/installer/FinderPreview.swift",
                            str(root), str(Path(os.environ["RUNNER_TEMP"]) / "Windows/Installer.png")],
                           check=True, timeout=70)
    finally:
        for attempt in range(5):
            if subprocess.call(["hdiutil", "detach", mount["dev-entry"]]) == 0:
                break
            time.sleep(1)
        else:
            raise RuntimeError(f"Could not eject {root}")
    verify_app(source, installed)
    print("Verified read-only disk, Finder layout, Applications link and copy after eject", flush=True)


if __name__ == "__main__":
    package(*(Path(arg).resolve() for arg in sys.argv[1:]))
