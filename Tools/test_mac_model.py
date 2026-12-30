#!/usr/bin/env python3
"""Local-only XCUITest driver. No data from an existing model or user's library."""
from pathlib import Path
import hashlib
import http.client
import json
import os
import platform
import plistlib
import re
import socket
import subprocess
import sys
import tempfile
import time


ALIAS = "lifeos-qwen"
RUNNER = "LifeOSUITests"
SCOPE = "LIFEOS_EPHEMERAL_SAVE_SCOPE"
PORT = "LIFEOS_LOCAL_TEST_PORT"


class VerificationError(RuntimeError):
    """Only bounded failure categories, never file paths, HTTP bodies or raw build output."""


def verify_file(path, expected):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
    if h.hexdigest() != expected:
        raise VerificationError("Unexpected model fixture")


def probe_json(port, path):
    # HTTPConnection neither honors proxy settings nor follows redirects.
    # Only /health may return 503 while b7348 loads the model.
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
    try:
        connection.request("GET", path, headers={"Accept": "application/json"})
        with connection.getresponse() as response:
            if response.status == 503 and path == "/health":
                return None
            if response.status != 200:
                raise VerificationError(f"Unexpected local {path} status {response.status}")
            body = response.read(65_537)
            if len(body) > 65_536:
                raise VerificationError("Oversized local model response")
            value = json.loads(body)
            if not isinstance(value, dict) or "error" in value:
                raise VerificationError("Unexpected local model response")
            return value
    finally:
        connection.close()


def verify_server(service, port):
    if service.poll() is not None:
        raise VerificationError("Local model server exited before verification")
    listeners = subprocess.check_output(
        ["/usr/sbin/lsof", "-nP", "-a", "-p", str(service.pid), "-iTCP", "-sTCP:LISTEN", "-Fn"],
        text=True, stderr=subprocess.DEVNULL)
    if [s for s in listeners.splitlines() if s.startswith("n")] != [f"n127.0.0.1:{port}"]:
        raise VerificationError("Expected just one test-owned loopback listener")
    # b7348 tools/server/server-context.cpp exposes both Ollama "models"
    # and OpenAI-compatible "data". Verify the same list LifeOS would read.
    listing = probe_json(port, "/v1/models")
    entries = listing.get("data")
    if (listing.get("object") != "list" or not isinstance(entries, list) or len(entries) != 1
            or not isinstance(entries[0], dict) or entries[0].get("object") != "model"
            or entries[0].get("id") != ALIAS or entries[0].get("owned_by") != "llamacpp"):
        raise VerificationError("Expected the single approved local model")


def check_inference(raw):
    # A cancelled stream can already have HTTP status 200. Require exactly
    # three successful requests AND three nonzero generation timings.
    posts = re.findall(r"\brequest: POST ([^\r\n]*)", raw)
    generated = [int(value) for value in re.findall(r"(?<!prompt )\beval time\s*=[^\n]*/\s*(\d+)\s+tokens", raw)]
    if (posts != ["/v1/chat/completions 127.0.0.1 200"] * 3
            or len(generated) != 3 or min(generated) <= 0):
        raise VerificationError(f"Unexpected local inference: {len(posts)} POSTs, {len(generated)} generations")
    return len(posts), generated


def allow_file_panel():
    # The opt-in alone does not authorize opening a file panel in a developer's
    # account or on a self-hosted machine. Ordinary local runs stop at Review Export.
    required = {"LIFEOS_TEST_MAC_SAVE": "1", "CI": "true", "GITHUB_ACTIONS": "true",
                "RUNNER_OS": "macOS", "LIFEOS_MAC_RUNNER_ENVIRONMENT": "github-hosted"}
    return all(os.environ.get(k) == v for k, v in required.items())


def derived_descriptor(products, port, save):
    # xcodebuild.xctestrun(5): preserve __TESTROOT__ by placing a private
    # derivative next to the generated file. Do not change the shared scheme.
    plans = []
    for path in products.glob("LifeOS*.xctestrun"):
        if path.is_symlink() or not path.is_file():
            continue
        with path.open("rb") as stream:
            data = plistlib.load(stream)
        if "TestConfigurations" in data:
            targets = [target for config in data["TestConfigurations"] for target in config["TestTargets"]
                       if RUNNER in (target.get("BlueprintName"), target.get("ProductModuleName"))]
        else:
            targets = [data[RUNNER]] if RUNNER in data else []
        if len(targets) == 1:
            plans.append((data, targets[0]))
    if len(plans) != 1:
        raise VerificationError("Expected one generated native UI test configuration")
    data, target = plans[0]
    # Disable automatic screenshots and recordings, including on failure.
    # Explicit application-window images and the verified data attachment survive.
    target["SystemAttachmentLifetime"] = "keepNever"
    target["UserAttachmentLifetime"] = "keepAlways"
    runner = target.setdefault("EnvironmentVariables", {})
    runner[PORT] = str(port)
    runner[SCOPE] = "isolated-hosted" if save else "preview-only"
    return plistlib.dumps(data, sort_keys=False)


def failure_context(log):
    """Report only source locations and known failure categories from the private XCTest log."""
    locations = set()
    categories = set()
    safe = ("unexpectedRequest", "unexpectedResult", "creation", "unsafeOutput", "savePanel", "folderNavigation", "unsafeDestination",
            "saveFailed", "missing", "structure", "scope", "graph", "receipt", "output", "citations",
            "consentOffscreen", "consentUnchanged", "sendUnavailable")
    with log.open("rb") as lines:
        for line in lines:
            if b"error:" not in line and b"threw error" not in line:
                continue
            text = line[:4096].decode("utf-8", "replace")
            locations.update(re.findall(r"(?:LocalInferenceUITests|ControlExportVerifier)\.swift:\d{1,5}", text))
            categories.update(k for k in safe if re.search(r"\b" + k + r"\b", text))
    return ", ".join(sorted(locations)[:8] + sorted(categories)) or "no XCTest source diagnostic"


def run_ui(work, derived, result, port, save):
    env = dict(os.environ)
    for key in (PORT, SCOPE, "LIFEOS_TEST_MAC_SAVE"):
        env.pop(key, None)
        env.pop("TEST_RUNNER_" + key, None)
    options = ["-destination", "platform=macOS,arch=arm64"]

    def run(phase, args):
        # XCTest logs include paths typed into Go to Folder. Keep raw output
        # in the short-lived private workspace, never print it in CI.
        with (work / (phase + ".log")).open("xb") as log:
            command = ["xcodebuild", phase, *args, *options]
            status = subprocess.run(command, env=env, stdout=log, stderr=subprocess.STDOUT).returncode
        if status:
            diagnostic = failure_context(work / (phase + ".log"))
            raise VerificationError(f"Native model verification failed in {phase} (status {status}, {diagnostic})")

    run("build-for-testing", ["-project", "LifeOS.xcodeproj", "-scheme", "LifeOS", "-configuration", "Debug",
                              "-derivedDataPath", str(derived)])
    products = derived / "Build" / "Products"
    content = derived_descriptor(products, port, save)
    with tempfile.NamedTemporaryFile(dir=products, prefix=".local-", suffix=".xctestrun") as plan:
        plan.write(content)
        plan.flush()
        run("test-without-building", ["-xctestrun", plan.name, "-parallel-testing-enabled", "NO",
                                     "-only-testing:LifeOSUITests/LocalInferenceUITests",
                                     "-resultBundlePath", str(result)])


def export_digest(work, result):
    # A skipped Save As path cannot be recorded as a successful native export.
    destination = work / "attachments"
    subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", str(result),
                    "--output-path", str(destination)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    metadata = json.loads((destination / "manifest.json").read_bytes())
    files = [item["exportedFileName"] for group in metadata for item in group["attachments"]
             if item.get("suggestedHumanReadableName", "").startswith("LifeOS-Verified-Run")]
    if len(files) != 1 or Path(files[0]).name != files[0]:
        raise VerificationError("Expected one verified native export attachment")
    archive = destination / files[0]
    if archive.is_symlink() or not archive.is_file() or not 0 < archive.stat().st_size <= 1_048_576:
        raise VerificationError("Unexpected native export attachment")
    payload = archive.read_bytes()
    if json.loads(payload).get("format") != "org.lifeos.control":
        raise VerificationError("Invalid native export attachment")
    return hashlib.sha256(payload).hexdigest()


def serve(work, derived, result):
    # Run only the exact server from the checked distribution, with a private
    # HOME and no inherited environment, persistent sessions or external binds.
    root = work / "llama-b7348"
    model = work / "Qwen3-4B-Q4_K_M.gguf"
    verify_file(model, "7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5")
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    command = [str(root / "llama-server"), "-m", str(model), "--host", "127.0.0.1", "--port", str(port),
               "--alias", ALIAS, "--no-webui", "--no-slots", "-c", "8192", "-np", "1",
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
            while time.monotonic() < deadline:
                if service.poll() is not None:
                    raise VerificationError("Model service terminated during startup, status " + str(service.returncode))
                try:
                    health = probe_json(port, "/health")
                    if health is not None:
                        if health.get("status") != "ok":
                            raise VerificationError("Unexpected model health response")
                        break
                except OSError:
                    pass
                time.sleep(0.5)
            else:
                raise VerificationError("Local model did not become ready")
            verify_server(service, port)
            print("Verified the model and loopback listener. Running native app and XPC with synthetic data.", flush=True)
            save = allow_file_panel()
            print("Testing isolated Save As." if save else "Stopping at export preview.", flush=True)
            run_ui(work, derived, result, port, save)
            if service.poll() is not None:
                raise VerificationError("Local model server exited during testing")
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
    posts, generated = check_inference(raw)
    record = {"macOS": platform.mac_ver()[0], "architecture": platform.machine(), "model": model.name,
              "server": "llama.cpp b7348 (CPU)", "provider": "OpenAI-compatible loopback",
              "modelID": ALIAS, "posts": posts, "serverEvalTokens": generated, "synthetic": True}
    if save:
        record["nativeExportSHA256"] = export_digest(work, result)
    print(json.dumps(record), flush=True)
    if os.environ.get("LIFEOS_MODEL_RESULT"):
        with result.with_suffix(".json").open("x", encoding="utf-8") as file:
            json.dump(record, file, ensure_ascii=False, indent=2)
            file.write("\n")


if __name__ == "__main__":
    if (sys.platform != "darwin" or platform.machine() != "arm64" or len(sys.argv) != 4
            or os.environ.get("LIFEOS_TEST_MAC_MODEL") != "1"):
        raise SystemExit("Use script/test-mac-model.sh on a clean Apple Silicon test machine.")
    try:
        serve(*(Path(arg).resolve() for arg in sys.argv[1:]))
    except VerificationError as error:
        raise SystemExit(str(error)) from None
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError, http.client.HTTPException,
            KeyError, TypeError, AttributeError, plistlib.InvalidFileException):
        raise SystemExit("Local model verification could not read or validate the test environment.") from None
