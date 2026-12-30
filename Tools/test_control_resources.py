#!/usr/bin/env python3
"""Black-box tool and knowledge tests. Only an isolated temporary synthetic library is touched."""
import argparse
from contextlib import contextmanager
from hashlib import sha256
import json
from pathlib import Path
import selectors
import subprocess
import sys
from tempfile import TemporaryDirectory

FIXTURE = Path(__file__).resolve().parents[1] / "Examples" / "Toolbox" / "MatchLines"
TOOL = "org_example_match_lines"
HIDDEN = "UNSELECTED_CONTROL_FIXTURE"
INVALID = "0" * 64
META = {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": {}}

# The only network-enabled test is an explicit opt-in. Freeze the public
# fixture in this repository at the 0.2 baseline. No caller-provided service,
# remote, path, credential or working-tree content is transmitted.
PUBLIC_SOURCE = {"owner": "airanluo-dot", "repository": "LifeOS",
                 "ref": "e6625a1b3826fa2f9e945ec2cec53d6cd95c7f41",
                 "subdirectory": "Examples/Extensions/Reading"}
PUBLIC_FILES = {
    "article.json": "577065cc871ca40bd5449a7a70ab92d489d843392241a1b332f7fef3e90279fe",
    "manifest.json": "9e33ef76d6fbba7d222b37f2dd4716265f5020e0ee8c0c47834577a55342b760",
}


class Client:
    def __init__(self, lifeos):
        self.program = [str(Path(lifeos).resolve()), "control"]
        self.positive = self.negative = self.frames = 0

    def run(self, *args, reject=False):
        result = subprocess.run(self.program + list(args), input=b"", timeout=45, capture_output=True)
        assert HIDDEN.encode() not in result.stderr
        if reject:
            assert result.returncode == 1 and not result.stdout and result.stderr.startswith(b"LifeOS: "), (
                args[0:2], result.returncode, result.stderr.decode())
            if isinstance(reject, str):
                assert result.stderr.decode().strip() == "LifeOS: " + reject, result.stderr.decode()
            self.negative += 1
            return
        assert result.returncode == 0, (args[0:2], result.stderr.decode())
        assert HIDDEN.encode() not in result.stdout
        self.positive += 1
        return json.loads(result.stdout)

    def approve(self, args, *flags):
        review = self.run(*args)
        return self.run(*args, *flags, "--confirm", review["sha256"])

    @contextmanager
    def mcp(self, args):
        review = self.run(*args)
        process = subprocess.Popen(self.program + args + ["--read", "--confirm", review["sha256"]],
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, bufsize=0)
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(process.stdout, selectors.EVENT_READ)

                def send(method, **params):
                    self.frames += 1
                    message = {"jsonrpc": "2.0", "id": self.frames, "method": method,
                               "params": {"_meta": META, **params}}
                    process.stdin.write(json.dumps(message).encode() + b"\n")
                    if not selector.select(timeout=15):
                        raise TimeoutError(method)
                    content = process.stdout.readline()
                    assert content and HIDDEN.encode() not in content, method
                    reply = json.loads(content)
                    assert reply["id"] == self.frames and reply["jsonrpc"] == "2.0"
                    return reply

                yield send
                process.stdin.close()
                assert process.wait(timeout=10) == 0
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            process.stdout.close()
            process.stderr.close()


async def verify_sdk(command, inputs):
    """Optional interoperability test for an already-installed Python MCP client."""
    from contextlib import AsyncExitStack
    from importlib.metadata import version

    import mcp
    from mcp.client.stdio import stdio_client

    server = mcp.StdioServerParameters(command=command[0], args=[str(item) for item in command[1:]])
    sdk = version("mcp")
    modern = sdk.startswith("2.")
    async with AsyncExitStack() as stack:
        if modern:
            client = await stack.enter_async_context(mcp.Client(server))
            protocol = client.protocol_version
            assert protocol == "2026-07-28"
        else:
            pipes = await stack.enter_async_context(stdio_client(server))
            client = await stack.enter_async_context(mcp.ClientSession(*pipes))
            protocol = (await client.initialize()).protocolVersion
            assert protocol == "2025-11-25"
        catalog = (await client.list_tools()).tools
        assert {entry.name for entry in catalog} == {TOOL, "lifeos_search", "lifeos_read"}

        async def call(name, **arguments):
            reply = await client.call_tool(name, arguments)
            return reply.structured_content if modern else reply.structuredContent

        first = await call("lifeos_search", query="", limit=1)
        second = await call("lifeos_search", query="", limit=1, cursor=first["nextCursor"])
        assert [item["items"][0]["ref"] for item in (first, second)] == inputs
        assert (await call("lifeos_read", ref=inputs[0]))["status"] == "exact"
        assert len((await call(TOOL, ref=inputs[0], query="周三"))["matches"]) == 2
        return {"sdk": sdk, "protocol": protocol, "tools": len(catalog)}


def verify_reapproval(client, db, initial):
    """Every call starts a new process. A restored declaration is not an old grant."""
    pin = initial["ref"]
    first = client.run("preview", db, pin)
    grants = first["preview"]["requiredTools"]
    assert len(grants) == 1 and grants[0].endswith("/lifeos_search")

    def command(review):
        return ["run", db, pin, "--review", review["sha256"], "--read", "--write"]

    client.approve(["tools", "disable", db, "lifeos_search"])
    client.run("preview", db, pin, reject="toolDenied")
    client.approve(["tools", "enable", db, "lifeos_search"], "--allow", "searchSelection")
    reviewed = client.run("preview", db, pin)
    assert first["preview"]["tools"] == reviewed["preview"]["tools"]
    assert first["sha256"] != reviewed["sha256"] and reviewed["preview"]["catalogRevision"]
    client.run(*command(first), "--tool", grants[0], reject="stalePreview")
    pending = client.run(*command(reviewed), "--tool", grants[0])
    assert pending["value"]["state"] == "awaitingApproval"
    pin = pending["ref"]
    prior = client.run("preview", db, pin)
    # The gate cannot reach the completed search again. The original manifest
    # remains in history, but no current tool grant or catalog is needed.
    client.approve(["tools", "disable", db, "lifeos_search"])
    renewed = client.run("preview", db, pin)
    assert prior["sha256"] == renewed["sha256"]
    assert all(renewed["preview"][key] == [] for key in ("tools", "offeredTools", "requiredTools"))
    assert renewed["preview"].get("catalogRevision") is None
    assert renewed["preview"]["run"]["value"]["toolBindings"] == reviewed["preview"]["tools"]
    gate = ["--gate", renewed["preview"]["gate"]["id"]]
    client.run(*command(renewed), *gate, "--tool", grants[0], reject="toolDenied")
    resumed = client.run(*command(renewed), *gate)
    assert resumed["value"]["state"] == "completed"
    assert resumed["value"]["approvedTools"] == []
    assert resumed["value"]["toolBindings"] == pending["value"]["toolBindings"]
    tool = [r for r in pending["value"]["receipts"] if r["kind"] == "tool"]
    assert len(tool) == 1 and tool[0]["state"] == "completed"
    assert tool == [r for r in resumed["value"]["receipts"] if r["kind"] == "tool"]
    assert resumed["value"]["steps"][0]["attempt"] == 1
    client.approve(["tools", "enable", db, "lifeos_search"], "--allow", "searchSelection")


def verify(client, root, use_sdk=False):
    demo = root / "Demo"
    initial = client.run("sample", demo)
    db = demo / "LifeOS.sqlite"
    verify_reapproval(client, db, initial)
    tool = FIXTURE / "tool.json"
    allow = ["--allow", "readSelection"]
    installed = client.run("tools", "list", db)
    assert len(installed) == 6 and all(t["builtin"] and t["enabled"] for t in installed)
    inspect = client.run("tools", "inspect", db, tool)
    assert inspect["preview"]["required"] == ["readSelection"]
    assert inspect["preview"]["proposed"]["manifestSHA256"] == sha256(tool.read_bytes()).hexdigest()
    install = ["tools", "install", db, tool]
    client.run(*install, "--confirm", inspect["sha256"], reject=True)
    client.run(*install, *allow, "--confirm", INVALID, reject=True)
    client.run(*install, *allow, "--allow", "readSelection", "--confirm", inspect["sha256"], reject=True)
    ready = client.run(*install, *allow, "--confirm", inspect["sha256"])
    assert ready["current"]["enabled"] and ready["current"]["id"] == TOOL
    client.run(*install, *allow, "--confirm", inspect["sha256"], reject=True)
    exported = root / "export.json"
    client.run("tools", "export", db, TOOL, exported)
    assert exported.read_bytes() == tool.read_bytes()
    client.run("tools", "export", db, TOOL, exported, reject=True)
    for suffix in ("yaml", "md", "csv", "zip"):
        path = root / ("export." + suffix)
        client.run("tools", "export", db, TOOL, path)
        converted = client.run("tools", "inspect", db, path, "--tool", TOOL)
        assert converted["preview"]["proposed"]["manifestSHA256"] == sha256(tool.read_bytes()).hexdigest()
        assert converted["preview"]["fileSHA256"] == sha256(path.read_bytes()).hexdigest()
        client.run("tools", "inspect", db, path, "--tool", "other", reject=True)
    # A mixed package requires choosing one extension. Changing unselected data
    # after review must also invalidate approval for the reviewed file.
    package = root / "mixed.json"
    source = tool.read_text(encoding="utf-8")
    second = "fixture_second"
    data = {"format": "org.lifeos.control", "version": 1, "agents": [], "workflows": [],
            "artifacts": [], "runs": [], "tools": [{"version": 1, "manifest": source},
                {"version": 1, "manifest": source.replace(TOOL, second)}]}
    package.write_text(json.dumps(data), encoding="utf-8")
    available = client.run("tools", "inspect", db, package)
    assert available["action"] == "tools.choose" and len(available["tools"]) == 2
    client.run("tools", "install", db, package, *allow, "--confirm", INVALID, reject=True)
    choice = ["tools", "install", db, package, "--tool", second]
    selected = client.run(*choice)
    package.write_text(json.dumps(data) + "\n", encoding="utf-8")
    client.run(*choice, *allow, "--confirm", selected["sha256"], reject=True)
    assert client.approve(choice, *allow)["current"]["id"] == second
    client.approve(["tools", "uninstall", db, second])
    client.run("tools", "uninstall", db, "lifeos_read", reject=True)
    changed = root / "next.json"
    changed.write_text(tool.read_text(encoding="utf-8").replace('"version": 1', '"version": 2'), encoding="utf-8")
    assert client.approve(["tools", "install", db, changed], *allow)["current"]["version"] == 2
    assert [v["version"] for v in client.run("tools", "versions", db, TOOL)] == [2, 1]
    rolled = client.approve(["tools", "rollback", db, TOOL, "1"], *allow)
    assert rolled["current"]["version"] == 1

    folder = root / "Checkout"
    folder.mkdir()
    note = folder / "01.md"
    body = (FIXTURE / "notes.md").read_bytes()
    note.write_bytes(body)
    other = folder / "02.json"
    other.write_text('{"topic":"synthetic"}', encoding="utf-8")
    (folder / "03.md").write_bytes(body)
    (folder / "04.json").write_text('{"duplicated":true,"duplicated":false}', encoding="utf-8")
    (folder / ".private.md").write_text(HIDDEN, encoding="utf-8")
    (folder / "ignored.txt").write_text(HIDDEN, encoding="utf-8")
    local = ["knowledge", "local", db, folder, "Synthetic", "study"]
    preview = client.run(*local, "--text")
    files = preview["preview"]["files"]
    assert [item["state"] for item in files] == ["new", "new", "duplicate", "conflict"]
    assert preview["preview"]["suggested"] == [1, 2] and preview["preview"]["skipped"] == 2
    assert files[0]["sha256"] == sha256(body).hexdigest()
    assert client.run("knowledge", "list", db) == []
    commit = ["--confirm", preview["sha256"]]
    for indices in ("1,1", "0", "-1", "4", "1,99", "1,"):
        client.run(*local, "--select", indices, *commit, reject=True)
    note.write_text("Changed before confirmation", encoding="utf-8")
    client.run(*local, "--select", "1", *commit, reject=True)
    assert client.run("knowledge", "list", db) == []
    note.write_bytes(body)
    saved = client.run(*local, "--select", "1,2", *commit)
    assert len(saved["records"]) == 2
    source = saved["binding"]
    assert client.run("knowledge", "list", db) == [source]
    assert str(folder) not in json.dumps(source)
    original, foreign = saved["records"]
    assert "revision=" in original and "revision=" in source["ref"]
    client.run(*local, "--select", "1,2", *commit, reject=True)

    arguments = root / "query.json"
    arguments.write_text('{"index":1,"query":"周三"}', encoding="utf-8")
    call = ["tools", "call", db, TOOL, arguments, original]
    checked = client.run(*call)
    assert checked["preview"]["inputs"] == [original]
    client.run(*call, "--confirm", checked["sha256"], reject=True)
    client.run(*call[:-1], foreign, "--read", "--confirm", checked["sha256"], reject=True)
    client.run(*call, foreign, "--read", "--confirm", checked["sha256"], reject=True)
    answer = client.run(*call, "--read", "--confirm", checked["sha256"])
    assert len(answer["result"]["matches"]) == 2 and answer["references"] == [original]
    assert "lifeos:" not in json.dumps(answer["result"])
    arguments.write_text('{"index":1,"query":"周六"}', encoding="utf-8")
    client.run(*call, "--read", "--confirm", checked["sha256"], reject=True)
    arguments.write_text('{"index":1,"index":1,"query":"x"}', encoding="utf-8")
    client.run(*call, reject=True)

    mcp = ["tools", "mcp", db, "--tool", TOOL, original, "--calls", "5", "--seconds", "45"]
    client.run(*mcp, "--tool", TOOL, reject=True)
    client.run(*mcp, "--read", reject=True)
    with client.mcp(mcp) as send:
        tools = send("tools/list")["result"]["tools"]
        assert [entry["name"] for entry in tools] == [TOOL]
        assert "ref" in tools[0]["inputSchema"]["properties"]
        denied = send("tools/call", name=TOOL, arguments={"ref": foreign, "query": "topic"})
        assert denied["result"]["isError"] and denied["result"]["structuredContent"]["status"] == "unavailable"
        valid = send("tools/call", name=TOOL, arguments={"ref": original, "query": "周三"})
        assert len(valid["result"]["structuredContent"]["matches"]) == 2
        assert not client.approve(["tools", "disable", db, TOOL])["current"]["enabled"]
        revoked = send("tools/call", name=TOOL, arguments={"ref": original, "query": "周三"})
        assert revoked["error"]["code"] == 1001
    client.run(*mcp, reject=True)
    # The disabled release is already installed. Reusing its manifest must
    # neither silently reactivate it nor claim a successful installation.
    paused = client.run(*install)
    assert paused["action"] == "tools.enableRequired"
    assert paused["preview"]["nextCommand"] == "lifeos control tools enable DB " + TOOL
    assert paused["preview"]["required"] == [] and not paused["preview"]["installed"]["enabled"]
    assert client.run("tools", "inspect", db, tool)["sha256"] == paused["sha256"]
    client.run(*install, *allow, "--confirm", paused["sha256"], reject="approvalRequired")
    client.run("tools", "enable", db, TOOL, *allow, "--confirm", paused["sha256"], reject="stalePreview")
    assert not next(item for item in client.run("tools", "list", db) if item["id"] == TOOL)["enabled"]
    assert client.approve(["tools", "enable", db, TOOL], *allow)["current"]["enabled"]
    interoperability = None
    if use_sdk:
        import asyncio

        args = ["tools", "mcp", db, "--tool", TOOL, "--tool", "lifeos_search", "--tool", "lifeos_read",
                original, foreign, "--calls", "8", "--seconds", "45"]
        approval = client.run(*args)
        command = client.program + args + ["--read", "--confirm", approval["sha256"]]
        interoperability = asyncio.run(verify_sdk(command, [original, foreign]))

    other.unlink()
    note.write_text("# A revised synthetic lesson\n", encoding="utf-8")
    sync = ["knowledge", "sync", db, source["ref"], "--folder", folder]
    check = client.run(*sync, "--text")
    assert check["preview"]["suggested"] == []
    assert check["preview"]["files"][0]["state"] == "changed"
    assert check["texts"][0]["previous"] == body.decode()
    assert any(item["state"] == "missing" for item in check["preview"]["files"])
    updated = client.run(*sync, "--select", "1", "--confirm", check["sha256"])
    client.run(*sync, reject=True)
    client.run("knowledge", "detach", db, source["ref"], reject=True)
    assert updated["binding"]["count"] == 2 and len(updated["records"]) == 1
    current = updated["records"][0]
    assert original != current
    arguments.write_text('{"index":1}', encoding="utf-8")
    read = ["tools", "call", db, "lifeos_read", arguments]
    assert client.approve(read + [original], "--read")["result"]["text"] == body.decode()
    assert "revised" in client.approve(read + [current], "--read")["result"]["text"]
    client.approve(["knowledge", "detach", db, updated["binding"]["ref"]])
    assert client.run("knowledge", "list", db) == []
    assert "synthetic" in client.approve(read + [foreign], "--read")["result"]["text"]

    # Attaching, detaching, and attaching the same duplicate bytes is a new
    # owner decision. The old receipt cannot be replayed, even though both
    # file lists are identical. Unrelated writes must not change this digest.
    again = client.run(*local)
    assert again["preview"]["files"][0]["state"] == "duplicate"
    client.approve(["tools", "disable", db, "lifeos_locate"])
    assert client.run(*local, "--text")["sha256"] == again["sha256"]
    client.approve(["tools", "enable", db, "lifeos_locate"], "--allow", "locateSelection")
    first = client.run(*local, "--select", "1", "--confirm", again["sha256"])
    client.approve(["knowledge", "detach", db, first["binding"]["ref"]])
    reattach = client.run(*local)
    assert reattach["preview"] == again["preview"] and reattach["sha256"] != again["sha256"]
    client.run(*local, "--select", "1", "--confirm", again["sha256"], reject="stalePreview")
    second = client.run(*local, "--select", "1", "--confirm", reattach["sha256"])
    assert first["request"] != second["request"] and first["records"] != second["records"]
    client.approve(["knowledge", "detach", db, second["binding"]["ref"]])
    assert client.run("knowledge", "list", db) == []

    # No positive external approval. All repository checks below are strictly offline.
    github = ["knowledge", "github", db, "fixture", "study", "codex/review", "Synthetic", "study",
              "--subdirectory", "Docs"]
    review = client.run(*github)
    assert review["action"] == "knowledge.github.read" and review["preview"]["host"] == "api.github.com"
    client.run(*github, "--github", INVALID, reject=True)
    client.run(*github[:-1], "../elsewhere", reject=True)

    private = root / "Private"
    private.mkdir()
    (private / "a.md").write_text(HIDDEN, encoding="utf-8")
    protected = client.approve(["knowledge", "local", db, private, "Private", "restricted"], "--select", "1")
    client.run(*read, protected["records"][0], reject=True)
    client.approve(["tools", "uninstall", db, TOOL])
    assert client.run("tools", "list", db) == installed
    return interoperability


def verify_public(client, root):
    """Two explicitly approved GitHub reads for preview and frozen-file comparison."""
    demo = root / "PublicFixture"
    client.run("sample", demo)
    db = demo / "LifeOS.sqlite"
    target = PUBLIC_SOURCE
    command = ["knowledge", "github", db, target["owner"], target["repository"], target["ref"],
               "Public synthetic fixture", "study", "--subdirectory", target["subdirectory"]]
    request = client.run(*command)
    destination = request["preview"]
    if (request["action"] != "knowledge.github.read" or destination["method"] != "GET"
            or destination["host"] != "api.github.com" or destination["source"] != PUBLIC_SOURCE
            or destination["sendsCredentials"] or destination["sendsLocalContent"]):
        raise ValueError("The public read request differs from the reviewed fixture.")
    print(json.dumps({"stage": "reviewed", "host": destination["host"], "source": PUBLIC_SOURCE}), flush=True)
    read = command + ["--github", request["sha256"]]
    inspected = client.run(*read)
    preview = inspected["preview"]
    files = preview["files"]
    if (preview["commitSHA"] != target["ref"] or len(files) != 2
            or {item["path"]: item["sha256"] for item in files} != PUBLIC_FILES
            or not all(item["state"] == "new" for item in files)):
        raise ValueError("No files were imported. The public data differs from the checked-in fixture.")
    print(json.dumps({"stage": "checked", "files": PUBLIC_FILES}), flush=True)
    selected = client.run(*read, "--select", "1,2", "--confirm", inspected["sha256"])
    binding = selected["binding"]
    assert binding["github"] == target and binding["commitSHA"] == target["ref"]
    assert len(selected["records"]) == 2
    query = root / "read.json"
    query.write_text('{"index":1}', encoding="utf-8")
    for row, pin in zip(files, selected["records"], strict=True):
        receipt = client.approve(["tools", "call", db, "lifeos_read", query, pin], "--read")
        assert receipt["references"] == [pin]
        assert sha256(receipt["result"]["text"].encode("utf-8")).hexdigest() == PUBLIC_FILES[row["path"]]
    client.approve(["knowledge", "detach", db, binding["ref"]])
    assert client.run("knowledge", "list", db) == []
    print(json.dumps({"stage": "passed", "reviewedReads": 2, "verifiedDocuments": 2,
                      "acceptedCommands": client.positive, "data": "public synthetic fixture"}))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("lifeos", type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--sdk", action="store_true", help="Exercise the locally installed MCP SDK.")
    mode.add_argument("--public-github", action="store_true",
                      help="Approve read-only GET requests for the fixed public LifeOS synthetic fixture.")
    options = parser.parse_args()
    cli = Client(options.lifeos)
    with TemporaryDirectory(prefix="LifeOS-CLI-Resources-") as temporary:
        if options.public_github:
            verify_public(cli, Path(temporary))
            sys.exit(0)
        sdk = verify(cli, Path(temporary), use_sdk=options.sdk)
    print(json.dumps({"acceptedCommands": cli.positive, "rejectedCommands": cli.negative,
                      "mcpFrames": cli.frames, "externalReads": 0, "data": "synthetic", "interoperability": sdk}))
