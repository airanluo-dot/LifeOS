#!/usr/bin/env python3
"""Local-only XCUITest driver. No data from an existing model or user's library."""
from pathlib import Path
import hashlib
import json
import os
import platform
import re
import socket
import subprocess
import sys
import time
import urllib.request


def verify_file(path, expected):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
    if h.hexdigest() != expected:
        raise RuntimeError("Unexpected model fixture")


def serve(work, derived, result):
    # Run only the exact server from the checked distribution, with a private
    # HOME and no inherited environment, persistent sessions or external binds.
    root = work / "llama-b7348"
    model = work / "Qwen3-4B-Q4_K_M.gguf"
    verify_file(model, "7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5")
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(("127.0.0.1", 0))
        port = str(probe.getsockname()[1])
    command = [str(root / "llama-server"), "-m", str(model), "--host", "127.0.0.1", "--port", port,
               "--alias", "lifeos-qwen", "--no-webui", "--no-slots", "-c", "8192", "-np", "1",
               "-ngl", "0", "-t", "3", "-tb", "3", "--threads-http", "3", "--seed", "123", "--temp", "0",
               "--jinja", "--reasoning-budget", "0", "--chat-template-kwargs", '{"enable_thinking":false}']
    env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(work), "TMPDIR": str(work),
           "DYLD_LIBRARY_PATH": str(root), "GGML_METAL_PATH_RESOURCES": str(root)}
    output = work / "service.log"
    with output.open("wb") as log:
        service = subprocess.Popen(command, cwd=root, env=env, stdin=subprocess.DEVNULL,
                                   stdout=log, stderr=subprocess.STDOUT)
        try:
            deadline = time.monotonic() + 120
            http = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            while time.monotonic() < deadline:
                if service.poll() is not None:
                    raise RuntimeError("Model service terminated during startup, status " + str(service.returncode))
                try:
                    with http.open("http://127.0.0.1:" + port + "/health", timeout=2) as check:
                        if check.status == 200:
                            break
                except OSError:
                    pass
                time.sleep(0.5)
            else:
                raise RuntimeError("Local model did not become ready")
            listeners = subprocess.check_output(
                ["/usr/sbin/lsof", "-nP", "-a", "-p", str(service.pid), "-iTCP", "-sTCP:LISTEN", "-Fn"],
                text=True)
            if [s for s in listeners.splitlines() if s.startswith("n")] != ["n127.0.0.1:" + port]:
                raise RuntimeError("Expected just one test-owned loopback listener")
            print("Verified a private loopback server. Running native app and XPC with synthetic data.", flush=True)
            test_env = dict(os.environ, TEST_RUNNER_LIFEOS_LOCAL_TEST_PORT=port)
            subprocess.run(["xcodebuild", "test", "-project", "LifeOS.xcodeproj", "-scheme", "LifeOS",
                            "-configuration", "Debug", "-derivedDataPath", str(derived),
                            "-destination", "platform=macOS,arch=arm64", "-parallel-testing-enabled", "NO",
                            "-only-testing:LifeOSUITests/LocalInferenceUITests", "-resultBundlePath", str(result)],
                           env=test_env, check=True)
        finally:
            if service.poll() is None:
                service.terminate()
                try:
                    service.wait(timeout=12)
                except subprocess.TimeoutExpired:
                    service.kill()
                    service.wait()
    # An environment propagation failure would otherwise count an XCTSkip as success.
    raw = output.read_text(encoding="utf-8", errors="replace")
    posts = len(re.findall(r"POST /v1/chat/completions\b", raw))
    generated = [int(value) for value in re.findall(r"(?<!prompt )\beval time\s*=[^\n]*/\s*(\d+)\s+tokens", raw)]
    if posts != 3 or len(generated) != 3 or min(generated) <= 0:
        raise RuntimeError(f"Unexpected local inference counts: {posts} HTTP calls, {len(generated)} generations")
    record = {"macOS": platform.mac_ver()[0], "architecture": platform.machine(), "model": model.name,
              "server": "llama.cpp b7348 (CPU)", "provider": "OpenAI-compatible loopback",
              "posts": posts, "serverEvalTokens": generated, "synthetic": True}
    print(json.dumps(record), flush=True)
    if os.environ.get("LIFEOS_MODEL_RESULT"):
        with result.with_suffix(".json").open("x", encoding="utf-8") as file:
            json.dump(record, file, ensure_ascii=False, indent=2)
            file.write("\n")


if __name__ == "__main__":
    if (sys.platform != "darwin" or platform.machine() != "arm64" or len(sys.argv) != 4
            or os.environ.get("LIFEOS_TEST_MAC_MODEL") != "1"):
        raise SystemExit("Use script/test-mac-model.sh on a clean Apple Silicon test machine.")
    serve(*(Path(arg).resolve() for arg in sys.argv[1:]))
