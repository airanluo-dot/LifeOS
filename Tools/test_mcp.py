#!/usr/bin/env python3
"""Exercise the line-oriented, isolated MCP harness through a real subprocess."""
import json
import selectors
import subprocess
import sys


def verify(executable):
    session = subprocess.Popen([executable, "mcp-sample"], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
    with selectors.DefaultSelector() as poll:
        poll.register(session.stdout, selectors.EVENT_READ)

        def send(method, params, request=None):
            frame = {"jsonrpc":"2.0", "method":method,"params":params}
            if request is not None:
                frame["id"] = request
            session.stdin.write(json.dumps(frame,ensure_ascii=False).encode() + b"\n")
            if request is None:
                return
            if not poll.select(timeout=15):
                raise TimeoutError(method)
            output = session.stdout.readline()
            assert output, (method,session.poll())
            reply = json.loads(output)
            assert reply["jsonrpc"] == "2.0" and reply["id"] == request
            return reply["result"]

        try:
            response = send("initialize", {"protocolVersion":"2025-11-25","capabilities":{},
                                           "clientInfo":{"name":"LifeOS test","version":"1"}}, 1)
            assert response["protocolVersion"] == "2025-11-25"
            send("notifications/initialized", {})
            tools = send("tools/list", {}, 2)["tools"]
            assert {item["name"] for item in tools} == {
                "lifeos_search","lifeos_locate","lifeos_read","lifeos_neighbors","lifeos_explore","lifeos_evidence"
            }

            def search(query, request):
                result = send("tools/call",{"name":"lifeos_search","arguments":{"query":query}},request)
                return result["structuredContent"]["items"]

            hits = search("先试两周",3)
            assert len(hits) == 1 and "fragment=" in hits[0]["ref"] and "revision=" in hits[0]["ref"]
            assert search("私人备注",4) == []
            assert search("个人安排",5) == []
            result = send("tools/call",{"name":"lifeos_read","arguments":{"ref":hits[0]["ref"]}},6)
            assert "先试两周" in json.dumps(result["structuredContent"],ensure_ascii=False)
            session.stdin.close()
            assert session.wait(timeout=10) == 0
            print(json.dumps({"protocol":response["protocolVersion"], "readOnlyTools":len(tools),
                              "approvedQuoteHits":len(hits),"privateHits":0,"transport":"stdio"}))
        finally:
            if session.poll() is None:
                session.kill()
                session.wait()


if __name__ == "__main__":
    verify(sys.argv[1])
