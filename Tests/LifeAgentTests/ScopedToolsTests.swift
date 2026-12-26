import Foundation
import Dispatch
import LifeAgent
import LifeCore
import Testing

private typealias Object = [String: Any]
private struct Answer {
    let envelope: Object
    var result: Object { envelope["result"] as? Object ?? [:] }
    var body: Object { result["structuredContent"] as? Object ?? [:] }
    var status: String? { body["status"] as? String }
    var items: [Object] { body["items"] as? [Object] ?? [] }
    var error: Object { envelope["error"] as? Object ?? [:] }
    var code: Int? { error["code"] as? Int }
    var text: String { ((result["content"] as? [Object])?.first?["text"] as? String) ?? "" }
    init(_ data: Data?) throws {
        let bytes = try #require(data)
        envelope = try #require(try JSONSerialization.jsonObject(with: bytes) as? Object)
    }
}

private func frame(_ id: Any?, _ method: String, _ params: Object = [:]) throws -> Data {
    var object: Object = ["jsonrpc": "2.0", "method": method, "params": params]
    if let id { object["id"] = id }
    return try JSONSerialization.data(withJSONObject: object)
}

private func initialize(_ session: ScopedToolSession) async throws {
    let message = try frame("init", "initialize", [
        "protocolVersion": "2025-11-25", "clientInfo": ["name": "Fixture", "version": "1"],
        "capabilities": [:] as Object
    ])
    let response = try Answer(await session.handle(message))
    #expect(response.result["protocolVersion"] as? String == "2025-11-25")
    let notification = try frame(nil, "notifications/initialized")
    #expect(await session.handle(notification) == nil)
}

private func call(_ session: ScopedToolSession, _ id: Int, _ tool: String, _ args: Object) async throws -> Answer {
    let message = try frame(id, "tools/call", ["name": tool, "arguments": args])
    let response = try Answer(await session.handle(message))
    #expect(response.envelope["id"] as? Int == id)
    return response
}

private struct Scope {
    let f: ReviewFixture
    let relations: [Record]
    var refs: [Reference] { f.inputs + relations.map(\.ref) }
    var start: String { f.claim.ref.url.absoluteString }
    var clip: String { f.inputs[0].url.absoluteString }
    var region: String { f.inputs[1].url.absoluteString }

    static func make() async throws -> Scope {
        let f = try await ReviewFixture.make()
        let edges = try await f.library.commit(f.inputs.prefix(2).map { source in
            .create(kind: "relation", content: Content(
                title: "INTERNAL EDGE TITLE", edge: Edge(from: f.claim.ref, to: source, kind: "cites"),
                fields: ["private": "INTERNAL EDGE METADATA"]))
        }, reason: "synthetic citations")
        return Scope(f: f, relations: edges)
    }
}

@Suite("Scoped MCP requests and responses")
struct ScopedToolsTests {
    @Test func legacyLifecycleAndToolSchemas() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let session = try ScopedToolSession(library: f.library, inputs: f.inputs)
        let early = try Answer(await session.handle(frame(10, "tools/list")))
        #expect(early.code == -32602)
        let request = try frame(11, "initialize", [
            "protocolVersion": "2025-06-18", "clientInfo": ["name": "Fixture", "version": "1"],
            "capabilities": ["roots": ["listChanged": true]]
        ])
        let reply = try Answer(await session.handle(request))
        #expect(reply.result["protocolVersion"] as? String == "2025-11-25")
        let premature = try Answer(await session.handle(frame(12, "tools/list")))
        #expect(premature.code == -32602)
        #expect(try await session.handle(frame(nil, "notifications/initialized")) == nil)
        let list = try Answer(await session.handle(frame(13, "tools/list")))
        let definitions = try #require(list.result["tools"] as? [Object])
        #expect(definitions.compactMap { $0["name"] as? String } == ScopedReadTool.allCases.map(\.rawValue))
        for definition in definitions {
            let schema = try #require(definition["inputSchema"] as? Object)
            #expect(schema["type"] as? String == "object")
            #expect(schema["additionalProperties"] as? Bool == false)
            #expect((definition["annotations"] as? Object)?["readOnlyHint"] as? Bool == true)
        }
        let replay = try Answer(await session.handle(frame(13, "tools/list")))
        #expect(replay.code == -32600)
        let ping = try Answer(await session.handle(frame(14, "ping")))
        #expect(ping.code == nil)
        #expect(ping.result.isEmpty)
        let unknown = try Answer(await session.handle(frame(15, "resources/read")))
        #expect(unknown.code == -32601)
        #expect(try await call(session, 16, "lifeos_write", [:]).code == -32602)
    }

    @Test func currentProtocolChecksEveryRequestAndKeepsVersionsSeparate() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let session = try ScopedToolSession(library: f.library, inputs: f.inputs)
        let versionKey = "io.modelcontextprotocol/protocolVersion"
        let capsKey = "io.modelcontextprotocol/clientCapabilities"
        let incompatible = try frame(1, "server/discover", ["_meta": [versionKey: "2099-01-01", capsKey: Object()]])
        let rejected = try Answer(await session.handle(incompatible))
        #expect(rejected.code == -32022)
        #expect((rejected.error["data"] as? Object)?["requested"] as? String == "2099-01-01")
        let meta: Object = [versionKey: "2026-07-28", capsKey: Object()]
        let discovery = try Answer(await session.handle(frame(2, "server/discover", ["_meta": meta])))
        #expect(discovery.result["supportedVersions"] as? [String] == ["2026-07-28", "2025-11-25"])
        #expect(discovery.result["resultType"] as? String == "complete")
        #expect(discovery.result["cacheScope"] as? String == "private")
        let list = try Answer(await session.handle(frame(2, "tools/list", ["_meta": meta])))
        #expect(list.result["ttlMs"] as? Int == 0)
        let missing = try Answer(await session.handle(frame(3, "tools/list")))
        #expect(missing.code == -32602)
        let actual = try frame("x", "tools/call", [
            "_meta": meta, "name": "lifeos_read", "arguments": ["ref": f.inputs[0].url.absoluteString]
        ])
        let read = try Answer(await session.handle(actual))
        #expect(read.body["text"] as? String == "先试两周")
        #expect(read.envelope["id"] as? String == "x")
        #expect(read.result["resultType"] as? String == "complete")
        #expect((read.result["_meta"] as? Object)?["io.modelcontextprotocol/serverInfo"] != nil)
        let mixed = try Answer(await session.handle(frame(4, "initialize")))
        #expect(mixed.code == -32602)
    }

    @Test func grantCannotBeWidenedByGuessingLinksOrByMetadata() async throws {
        let scope = try await Scope.make(), f = scope.f
        defer { f.close() }
        let before = try await f.library.changes(after: 0, limit: 100).count
        let session = try ScopedToolSession(library: f.library, inputs: [f.inputs[0], f.secret.ref])
        try await initialize(session)
        let hit = try await call(session, 1, "lifeos_locate", ["ref": scope.clip])
        #expect(hit.status == "exact")
        #expect(hit.body["text"] == nil)
        let read = try await call(session, 2, "lifeos_read", ["ref": scope.clip])
        #expect(read.body["text"] as? String == "先试两周")
        #expect(read.body["ref"] as? String == scope.clip)
        #expect(!read.text.contains("PRIVATE"))
        #expect(!read.text.contains("NEVER"))
        let hidden = [f.audio.ref(f.audio.content.fragments[0].id), f.audio.ref, f.secret.ref, f.claim.ref,
                      Reference(library: f.library.id, object: UUID(), revision: UUID())]
        for (i, ref) in hidden.enumerated() {
            let denied = try await call(session, 3 + i, "lifeos_read", ["ref": ref.url.absoluteString])
            #expect(denied.status == "unavailable")
            #expect(denied.result["isError"] as? Bool == true)
            #expect(denied.text == #"{"status":"unavailable"}"#)
        }
        let injected = try await call(session, 20, "lifeos_read", ["ref": scope.clip, "access": "owner"])
        #expect(injected.status == "invalidArguments")
        let other = try await call(session, 21, "lifeos_search", ["query": "NEVER"])
        #expect(other.items.isEmpty)
        let visible = try await call(session, 22, "lifeos_search", ["query": ""])
        #expect(visible.items.compactMap { $0["ref"] as? String } == [scope.clip])
        let neighbors = try await call(session, 23, "lifeos_neighbors", ["ref": scope.clip])
        #expect(neighbors.items.isEmpty)
        #expect(try await f.library.changes(after: 0, limit: 100).count == before)
    }

    @Test func searchMatchesAuthorizedUIAndRejectsStaleOrForeignCursors() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let session = try ScopedToolSession(library: f.library, inputs: f.inputs)
        let other = try ScopedToolSession(library: f.library, inputs: f.inputs)
        try await initialize(session)
        try await initialize(other)
        let first = try await call(session, 1, "lifeos_search", ["query": "", "limit": 1])
        let token = try #require(first.body["nextCursor"] as? String)
        #expect(first.status == "page")
        let moved = try await call(other, 1, "lifeos_search", ["query": "", "limit": 1, "cursor": token])
        #expect(moved.code == -32602)
        #expect(try await call(session, 2, "lifeos_search", ["query": "试", "limit": 1, "cursor": token]).code == -32602)
        let second = try await call(session, 3, "lifeos_search", ["query": "", "limit": 1, "cursor": token])
        let lastToken = try #require(second.body["nextCursor"] as? String)
        let live = try await f.library.search("", as: .selection(f.inputs), limit: 2)
        #expect((first.items + second.items).compactMap { $0["ref"] as? String } == live.map(\.ref.url.absoluteString))
        #expect(try await call(session, 4, "lifeos_search", ["query": "", "limit": 1, "cursor": token]).code == -32602)
        var excluded = f.claim.content
        excluded.fields["memory"] = "quarantined"
        try await f.library.commit([.revise(base: f.claim.ref, content: excluded)], reason: "withdraw")
        let stale = try await call(session, 5, "lifeos_search", ["query": "", "limit": 1, "cursor": lastToken])
        #expect(stale.code == -32602)
        #expect(try await call(session, 6, "lifeos_locate", ["ref": f.claim.ref.url.absoluteString]).status == "unavailable")
    }

    @Test func explicitEdgeGrantIsRequiredAndReverseDirectionNeverChangesMeaning() async throws {
        let scope = try await Scope.make(), f = scope.f
        defer { f.close() }
        let noEdge = try ScopedToolSession(library: f.library, inputs: f.inputs)
        try await initialize(noEdge)
        #expect(try await call(noEdge, 1, "lifeos_neighbors", ["ref": scope.clip]).items.isEmpty)
        let missingEndpoint = try ScopedToolSession(library: f.library, inputs: [f.inputs[0], scope.relations[0].ref])
        try await initialize(missingEndpoint)
        #expect(try await call(missingEndpoint, 1, "lifeos_neighbors", ["ref": scope.clip]).items.isEmpty)
        let session = try ScopedToolSession(library: f.library, inputs: scope.refs)
        try await initialize(session)
        let reverse = try await call(session, 1, "lifeos_neighbors", ["ref": scope.clip, "direction": "incoming"])
        #expect(reverse.items.count == 1)
        let edge = try #require(reverse.items.first)
        #expect(edge["from"] as? String == scope.start)
        #expect(edge["to"] as? String == scope.clip)
        #expect(edge["kind"] as? String == "cites")
        #expect(edge["reversed"] as? Bool == true)
        #expect(!reverse.text.contains("INTERNAL"))
        let forward = try await call(session, 2, "lifeos_neighbors", ["ref": scope.start, "direction": "outgoing"])
        let ui = try await f.library.neighbors(f.claim.ref, as: .selection(scope.refs))
        #expect(forward.items.compactMap { $0["ref"] as? String } == ui.map(\.ref.url.absoluteString))
        let review = try await call(session, 3, "lifeos_evidence", ["ref": scope.start])
        let evidence = try await f.library.evidence(for: f.claim.ref, as: .selection(scope.refs))
        #expect(review.body["roots"] as? [String] == evidence.roots.map(\.url.absoluteString))
        #expect(review.body["facts"] as? String == "unverified")
        let partial = try await call(session, 4, "lifeos_evidence", ["ref": scope.start, "budget": 1])
        #expect(partial.body["truncated"] as? Bool == true)
    }

    @Test func explorePaginatesFindsTargetAndBindsCursorToQuery() async throws {
        let scope = try await Scope.make(), f = scope.f
        defer { f.close() }
        let session = try ScopedToolSession(library: f.library, inputs: scope.refs)
        try await initialize(session)
        var args: Object = ["ref": scope.start, "target": scope.region, "limit": 1, "direction": "outgoing",
                            "kinds": ["cites"], "depth": 2]
        let first = try await call(session, 1, "lifeos_explore", args)
        #expect(first.status == "page")
        let token = try #require(first.body["nextCursor"] as? String)
        args["cursor"] = token
        var changed = args
        changed["direction"] = "incoming"
        #expect(try await call(session, 2, "lifeos_explore", changed).code == -32602)
        let second = try await call(session, 3, "lifeos_explore", args)
        #expect(second.status == "found")
        let path = try #require(second.body["path"] as? [Object])
        let request = GraphQuery(start: f.claim.ref, target: f.inputs[1], direction: .outgoing, kinds: ["cites"], maxDepth: 2)
        let ui = try await f.library.explore(request, as: .selection(scope.refs))
        #expect(path.compactMap { $0["ref"] as? String } == ui.path?.map(\.relation.url.absoluteString))
        #expect(try await call(session, 4, "lifeos_explore", args).code == -32602)
        #expect(try await call(session, 5, "lifeos_explore",
                              ["ref": scope.start, "target": f.secret.ref.url.absoluteString]).status == "unavailable")
    }

    @Test func strictParsingRejectsDuplicateFieldsArraysFloatsAndOversizedFrames() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let session = try ScopedToolSession(library: f.library, inputs: f.inputs)
        let invalid = [
            #"{"jsonrpc":"2.0","id":1,"method":"ping","\u006dethod":"tools/call"}"#,
            #"{"jsonrpc":"2.0","id":1,}"#, "{", String(repeating: "[", count: 40)
        ]
        for value in invalid {
            let reply = try Answer(await session.handle(Data(value.utf8)))
            #expect(reply.code == -32700)
        }
        let big = try Answer(await session.handle(Data(repeating: 32, count: 65_537)))
        #expect(big.code == -32700)
        let batch = try Answer(await session.handle(Data("[]".utf8)))
        #expect(batch.code == -32600)
        for value: Any in [true, 1.25, NSNull()] {
            let reply = try Answer(await session.handle(frame(value, "tools/list")))
            #expect(reply.code == -32600)
        }
        try await initialize(session)
        for (i, wrong) in ([true, 1.5, 0, 17, "1", NSNull()] as [Any]).enumerated() {
            #expect(try await call(session, i, "lifeos_search", ["query": "", "limit": wrong]).status == "invalidArguments")
        }
        let latest = try await call(session, 20, "lifeos_read", ["ref": f.audio.ref.latest.url.absoluteString])
        #expect(latest.status == "invalidArguments")
        #expect(try await session.handle(frame(nil, "notifications/cancelled", ["requestId": -1])) == nil)
        #expect(try await session.handle(frame(nil, "tools/call", ["name": "lifeos_read"])) == nil)
    }

    @Test func hostControlsToolSetCallBudgetAndResponseQuota() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        #expect(throws: ReviewError.invalidScope) { try ScopedToolSession(library: f.library, inputs: [f.audio.ref.latest]) }
        #expect(throws: ReviewError.invalidScope) { try ScopedToolSession(library: f.library, inputs: f.inputs + f.inputs) }
        #expect(throws: ReviewError.overBudget) { try ScopedToolSession(library: f.library, inputs: f.inputs, maxCalls: 0) }
        let session = try ScopedToolSession(library: f.library, inputs: f.inputs, tools: [.search], maxCalls: 1)
        try await initialize(session)
        let names = try Answer(await session.handle(frame(1, "tools/list"))).result["tools"] as? [Object]
        #expect(names?.compactMap { $0["name"] as? String } == ["lifeos_search"])
        #expect(try await call(session, 2, "lifeos_read", ["ref": f.inputs[0].url.absoluteString]).code == -32602)
        let result = try await call(session, 3, "lifeos_search", ["query": ""])
        #expect(!result.items.isEmpty)
        #expect(result.items.allSatisfy { $0["text"] == nil })
        #expect(try await call(session, 4, "lifeos_search", ["query": ""]).status == "quotaExceeded")
        let tiny = try ScopedToolSession(library: f.library, inputs: f.inputs, maxBytes: 1)
        try await initialize(tiny)
        let limited = try await call(tiny, 1, "lifeos_read", ["ref": f.inputs[0].url.absoluteString])
        #expect(limited.status == "quotaExceeded")
        #expect(!limited.text.contains("先试"))
        await session.revoke()
        let revoked = try Answer(await session.handle(frame(7, "tools/list")))
        #expect(revoked.code == 1001)
    }

    @Test func cancellationAndRevocationSuppressInFlightReplies() async throws {
        for revoke in [false, true] {
            let f = try await ReviewFixture.make()
            defer { f.close() }
            let session = try ScopedToolSession(library: f.library, inputs: f.inputs)
            try await initialize(session)
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            // Hold a writer transaction so the query is definitely still in progress.
            let writer = Task.detached {
                try await f.library.commit([.create(kind: "note", content: Content(title: "Synthetic writer"))],
                    reason: "hold", beforeCommit: {
                        entered.signal()
                        _ = release.wait(timeout: .now() + 5)
                    })
            }
            let started = await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(returning: entered.wait(timeout: .now() + 5) == .success)
                }
            }
            try #require(started)
            let request = try frame("slow", "tools/call", ["name": "lifeos_read", "arguments": ["ref": f.inputs[0].url.absoluteString]])
            let active = Task { await session.handle(request) }
            let end = ContinuousClock.now.advanced(by: .seconds(2))
            while await session.activeRequestCount == 0, .now < end { await Task.yield() }
            #expect(await session.activeRequestCount == 1)
            if revoke { await session.revoke() }
            else { #expect(try await session.handle(frame(nil, "notifications/cancelled", ["requestId": "slow"])) == nil) }
            release.signal()
            _ = try await writer.value
            #expect(await active.value == nil)
            #expect(await session.activeRequestCount == 0)
            if !revoke {
                #expect(try await call(session, 9, "lifeos_read", ["ref": f.inputs[0].url.absoluteString]).status == "exact")
            }
        }
    }
}
