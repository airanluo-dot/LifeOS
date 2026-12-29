#!/usr/bin/env python3
"""Inspect a development ZIP without executing or extracting it. Code signing is verified on macOS."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import struct
import zipfile


def require(condition, label):
    if not condition:
        raise ValueError(label)


def inspect_macho(bundle, base, binary):
    executable = bundle.read(base + "MacOS/" + binary)
    magic, cpu, _, kind, commands, size, _, _ = struct.unpack_from("<IIIIIIII", executable)
    require((magic, cpu, kind) == (0xFEEDFACF, 0x0100000C, 2), "Mach-O arm64 application")
    require(32 + size <= len(executable) and commands <= size // 8, "command table")
    offset, build, signature = 32, None, False
    for _ in range(commands):
        command, length = struct.unpack_from("<II", executable, offset)
        require(8 <= length <= 32 + size - offset, "command size")
        if command == 0x32:
            build = struct.unpack_from("<III", executable, offset+8)
        if command == 0x1D:
            start, count = struct.unpack_from("<II", executable, offset+8)
            signature = count > 0 and start + count <= len(executable)
        offset += length
    require(build and build[0] == 1 and build[1] == 27 << 16 and build[2] >= 27 << 16, "build version")
    require(signature and base + "_CodeSignature/CodeResources" in bundle.namelist(), "missing code signature")


def inspect(path):
    fixtures = Path(__file__).resolve().parent.parent / "Sources/LifeCore/Fixtures"
    base = "LifeOS.app/Contents/"
    with zipfile.ZipFile(path) as bundle:
        names = bundle.namelist()
        require(len(set(names)) == len(names), "duplicate path")
        require(all(n.startswith("LifeOS.app/") and ".." not in n.split("/") and
                    not n.endswith(("AGENTS.md", ".sqlite", ".gguf")) for n in names), "unexpected path")
        require(sum(item.file_size for item in bundle.infolist()) < 512 * 1024 * 1024, "oversize inventory")
        require(bundle.testzip() is None, "ZIP CRC")
        info = plistlib.loads(bundle.read(base + "Info.plist"))
        require(info["LSMinimumSystemVersion"] == "27.0", "deployment")
        require(info["CFBundleIdentifier"] == "dev.airanluo.LifeOS", "identity")
        require(info["CFBundleURLTypes"][0]["CFBundleURLSchemes"] == ["lifeos"], "URL type")
        require(info["DTSDKName"].startswith("macosx27."), "Mac SDK")
        inspect_macho(bundle, base, "LifeOS")
        version = tuple(map(int, info["CFBundleShortVersionString"].split(".")))
        require(len(version) == 3 and min(version) >= 0, "application version")
        if version >= (0, 3, 0):
            service = base + "XPCServices/LifeOSNetwork.xpc/Contents/"
            network = plistlib.loads(bundle.read(service + "Info.plist"))
            require(network["CFBundleIdentifier"] == "dev.airanluo.LifeOS.Network", "XPC identity")
            require(network["CFBundleExecutable"] == "LifeOSNetwork", "XPC executable")
            require(network["CFBundlePackageType"] == "XPC!", "XPC bundle type")
            require(network["XPCService"]["ServiceType"] == "Application", "XPC service type")
            for field in ("LSMinimumSystemVersion", "CFBundleVersion", "CFBundleShortVersionString"):
                require(network[field] == info[field], "XPC " + field)
            ats = network.get("NSAppTransportSecurity", {})
            loopback = {host: {"NSExceptionAllowsInsecureHTTPLoads": True} for host in ("127.0.0.1", "::1")}
            require(ats == {"NSExceptionDomains": loopback}, "XPC transport policy")
            require(not any(n.startswith(service) and ("LifeCore" in n or "Fixtures" in n) for n in names),
                    "library content in XPC service")
            inspect_macho(bundle, service, "LifeOSNetwork")
        for locale in ("en", "zh-Hans"):
            require(base + "Resources/" + locale + ".lproj/Localizable.strings" in names, "localization")
        for name in ("trial.srt", "trial.m4a", "plan.pdf"):
            actual = bundle.read(base + "Resources/LifeOS_LifeCore.bundle/Contents/Resources/Fixtures/" + name)
            require(actual == (fixtures / name).read_bytes(), "sample mismatch")
    return dict(sha256=hashlib.sha256(path.read_bytes()).hexdigest(), size=path.stat().st_size,
                application="LifeOS", arch="arm64", macOS=info["LSMinimumSystemVersion"],
                codeSignaturePresent=True, version=info["CFBundleShortVersionString"], sdk=info["DTSDKName"],
                xcode=info["DTXcode"], fixturesVerified=3, localizations=["zh-Hans", "en"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("zip", type=Path)
    print(json.dumps(inspect(parser.parse_args().zip), indent=2))
