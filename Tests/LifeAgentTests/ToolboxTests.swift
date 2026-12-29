import Foundation
import LifeCore
import LifeAgent
import Testing

private let sampleID = "org_example_match_lines"
private let toolFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("Examples/Toolbox/MatchLines")

private func manifest() throws -> Data { try Data(contentsOf: toolFolder.appendingPathComponent("tool.json")) }

private func changing(_ before: String, to after: String) throws -> Data {
    let source = String(decoding: try manifest(), as: UTF8.self)
    return Data(source.replacingOccurrences(of: before, with: after).utf8)
}

private typealias Fields = [String: Any]
private func object(_ data: Data) throws -> Fields {
    try #require(try JSONSerialization.jsonObject(with: data) as? Fields)
}

private func body(_ result: ToolResult) throws -> Fields { try object(Data(result.text.utf8)) }

private func call(_ session: ToolSession, _ name: String, _ arguments: String) async throws -> ToolResult {
    try await session.invoke(name: "lifeos_" + name, arguments: Data(arguments.utf8))
}

private func rpc(_ id: Int, _ method: String, _ parameters: Fields = [:]) throws -> Data {
    var params = parameters
    params["_meta"] = ["io.modelcontextprotocol/protocolVersion": ScopedToolSession.currentVersion,
                       "io.modelcontextprotocol/clientCapabilities": Fields()] as Fields
    return try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params])
}

@Suite("Registry, restricted MCP and model tool round trips")
struct ToolboxTests {
    @Test func manifestsAreStrictAndCarryNoGrant() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let registry = ToolRegistry(library: f.library)
        let all = try await registry.catalog()
        #expect(all == ToolRegistry.builtins)
        #expect(all.map(\.id) == ScopedReadTool.allCases.map(\.rawValue))
        for item in all {
            #expect(try ToolDefinition.decode(item.manifest()) == item)
            #expect(try object(item.inputSchema)["additionalProperties"] as? Bool == false)
            #expect(try object(item.outputSchema)["additionalProperties"] as? Bool == false)
            #expect(!String(decoding: item.inputSchema, as: UTF8.self).contains("uri"))
            await #expect(throws: ToolboxError.permissionDenied) {
                try await registry.install(item.manifest(), approving: Set(item.capabilities))
            }
        }
        let data = try manifest()
        let tool = try ToolDefinition.decode(data)
        #expect(tool.id == sampleID && !tool.isBuiltin && !tool.enabled)
        #expect(try tool.manifest() == data)
        #expect(try JSONDecoder().decode(ToolDefinition.self, from: JSONEncoder().encode(tool)) == tool)
        for entry in [
            ("1,", "1.0,"), ("1,", "true,"), ("1,", "0,"), ("1,", "1000001,"),
            ("12,", "33,"), ("12,", "null,"), ("false,", "1,"), ("false,", "null,"),
            ("org_example_match_lines", "lifeos_read"), ("org_example_match_lines", "UpperCase"),
            ("提取匹配行", "x\\u202eabc"), ("提取匹配行", "https://example.test"),
            ("matchingLines", "shell"), ("readSelection", "unknown"),
            ("readSelection", "readSelection\", \"readSelection"),
            ("{", "{\"network\":true,"), ("{", "{\"path\":\"../\","),
            ("{", "{\"\\u0069d\":\"again\","), ("{", "{\"argv\":[],"),
            ("}", ",}"), ("org.lifeos.tool", "unrelated")
        ] {
            #expect(throws: ToolboxError.self) {
                try ToolDefinition.decode(changing(entry.0, to: entry.1))
            }
        }
        #expect(throws: ToolboxError.incompatibleAPI) {
            try ToolDefinition.decode(changing("\"api\": 1", to: "\"api\": 2"))
        }
        await #expect(throws: ToolboxError.permissionDenied) { try await registry.install(data, approving: []) }
        #expect(try await registry.catalog() == all)
    }

    @Test func allSixBuiltinsBridgeToOrdinalsAndPreserveApprovedReferences() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let edges = try await f.library.commit(f.inputs.prefix(2).map {
            .create(kind: "relation", content: Content(title: "INTERNAL", edge: Edge(from: f.claim.ref, to: $0, kind: "cites")))
        }, reason: "synthetic")
        let inputs = f.inputs + edges.map(\.ref)
        let registry = ToolRegistry(library: f.library)
        let session = try await registry.open(inputs: inputs, tools: Set(ToolRegistry.builtins.map(\.id)))
        let read = try await call(session, "read", #"{"index":1}"#)
        #expect(try body(read)["text"] as? String == "先试两周")
        #expect(read.references == [f.inputs[0]])
        #expect(read.digest == digest(Data(read.text.utf8)))
        #expect(read.bytes == read.text.utf8.count)
        let located = try await call(session, "locate", #"{"index":2}"#)
        #expect(try body(located)["index"] as? Int == 2)
        #expect(try body(located)["text"] == nil)
        let first = try await call(session, "search", #"{"query":"","limit":1}"#)
        #expect(first.status == "page")
        #expect(try body(first)["nextPage"] as? Int == 1)
        let page = try await call(session, "search", #"{"query":"","limit":1,"page":1}"#)
        #expect(page.references == [f.inputs[1]])
        await #expect(throws: ToolboxError.invalidArguments) {
            try await call(session, "search", #"{"query":"","limit":1,"page":1}"#)
        }
        let neighbors = try await call(session, "neighbors", #"{"index":1,"direction":"incoming"}"#)
        let edge = try #require(try (body(neighbors)["items"] as? [Fields])?.first)
        #expect(edge["index"] as? Int == 4)
        #expect(edge["fromIndex"] as? Int == 3)
        #expect(edge["toIndex"] as? Int == 1)
        #expect(edge["reversed"] as? Bool == true)
        let path = try await call(session, "explore", #"{"index":3,"targetIndex":2,"direction":"outgoing","depth":2}"#)
        #expect(path.status == "found")
        #expect(path.references.contains(f.inputs[1]))
        let evidence = try await call(session, "evidence", #"{"index":3}"#)
        #expect(Set(try body(evidence)["roots"] as? [Int] ?? []) == [1, 2])
        #expect(try body(evidence)["facts"] as? String == "unverified")
        for item in [read, located, first, page, neighbors, path, evidence] {
            for hidden in ["lifeos:", "PRIVATE", "NEVER", "UNAPPROVED", "INTERNAL", f.library.id.uuidString,
                           f.secret.id.uuidString, "Cursor", "approval", "_meta"] {
                #expect(!item.text.contains(hidden))
            }
        }
        #expect(await session.usage.remainingCalls == 56)
        #expect(await session.usage.activeRequests == 0)
    }

    @Test func malformedArgumentsAndPermissionWideningFailClosed() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let registry = ToolRegistry(library: f.library)
        let session = try await registry.open(inputs: f.inputs + [f.secret.ref], tools: ["lifeos_read"])
        for wrong in [
            "{}", "[]", "{}", #"{"index":1,"index":2}"#, #"{"index":1.0}"#,
            #"{"index":1,"ref":"lifeos://invalid"}"#, #"{"index":1,"purpose":"owner"}"#,
            #"{"index":1,"page":1}"#, #"{"index":true}"#, #"{"index":0}"#, #"{"index":-1}"#,
            #"{"index":5}"#, #"{"index":"1"}"#, #"{"index":18446744073709551615}"#
        ] {
            await #expect(throws: ToolboxError.invalidArguments) { try await call(session, "read", wrong) }
        }
        await #expect(throws: ToolboxError.permissionDenied) { try await call(session, "search", #"{"query":""}"#) }
        await #expect(throws: ToolboxError.unavailable) { try await call(session, "read", #"{"index":4}"#) }
        await #expect(throws: ToolboxError.permissionDenied) {
            try await registry.open(inputs: f.inputs, tools: ["lifeos_write"])
        }
        let search = try await registry.open(inputs: f.inputs, tools: ["lifeos_search"], maxCalls: 1)
        let visible = try await call(search, "search", #"{"query":"先试"}"#)
        #expect(!visible.text.contains("先试"))
        #expect(visible.references == [f.inputs[0]])
        await #expect(throws: ToolboxError.quotaExceeded) { try await call(search, "search", #"{"query":""}"#) }
        let tiny = try await registry.open(inputs: f.inputs, tools: ["lifeos_read"], maxBytes: 10)
        await #expect(throws: ToolboxError.quotaExceeded) { try await call(tiny, "read", #"{"index":1}"#) }
        var quarantine = f.audio.content
        quarantine.fields["memory"] = "quarantined"
        try await f.library.commit([.revise(base: f.audio.ref, content: quarantine)], reason: "synthetic withdrawal")
        await #expect(throws: ToolboxError.unavailable) { try await call(session, "read", #"{"index":1}"#) }
        await registry.revokeAll()
        #expect(await session.usage.closed)
        await #expect(throws: ToolboxError.revoked) { try await call(session, "read", #"{"index":2}"#) }
    }

    @Test func customToolDiscoveredOverMCPAndAppliedToAnAuthorizedFragment() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let registry = ToolRegistry(library: f.library)
        let installed = try await registry.install(manifest(), approving: [.readSelection])
        #expect(installed.enabled && !installed.isBuiltin)
        #expect(try installed.manifest() == manifest())
        let channel = try await registry.open(inputs: [f.inputs[0]], tools: [sampleID], expected: [installed])
        let list = try #require(try await channel.handle(rpc(1, "tools/list")))
        let result = try #require(try object(list)["result"] as? Fields)
        let tools = try #require(result["tools"] as? [Fields])
        #expect(tools.compactMap { $0["name"] as? String } == [sampleID])
        #expect((tools[0]["inputSchema"] as? Fields)?["required"] as? [String] == ["ref", "query"])
        #expect((tools[0]["outputSchema"] as? Fields)?["type"] as? String == "object")
        func request(_ name: String, _ ref: Reference) throws -> Data {
            try rpc(2, "tools/call", ["name": name, "arguments": ["query": "试", "ref": ref.url.absoluteString]])
        }
        let good = try #require(try await channel.handle(request(sampleID, f.inputs[0])))
        #expect(String(decoding: good, as: UTF8.self).contains("先试两周"))
        let denied = try #require(try await channel.handle(request(sampleID, f.audio.ref)))
        #expect(String(decoding: denied, as: UTF8.self).contains("unavailable"))
        let other = try #require(try await channel.handle(request("lifeos_read", f.inputs[0])))
        #expect(try (object(other)["error"] as? Fields)?["code"] as? Int == -32602)
        let record = try await f.library.commit([
            .create(kind: "text", content: Content(title: "Synthetic", text: String(decoding:
                try Data(contentsOf: toolFolder.appendingPathComponent("notes.md")), as: UTF8.self)))
        ], reason: "synthetic")[0]
        let model = try await registry.open(inputs: [record.ref], tools: [sampleID])
        let match = try await model.invoke(name: sampleID, arguments: Data(#"{"index":1,"query":"周三"}"#.utf8))
        #expect(try body(match)["matches"] as? [String] == ["周三晚复习，先试两周。", "如有冲突，周三改为周六。"])
        #expect(!match.text.contains("五天后"))
        #expect(match.references == [record.ref])
    }

    @Test func activationGenerationsInvalidateOldGrantsAcrossConnections() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let a = ToolRegistry(library: f.library)
        let b = ToolRegistry(library: try Library(at: f.directory.appendingPathComponent("library.sqlite")))
        let first = try await a.install(manifest(), approving: [.readSelection])
        let old = try await b.open(inputs: f.inputs, tools: [sampleID], expected: [first])
        try await a.disable(sampleID)
        await #expect(throws: ToolboxError.permissionDenied) { try await a.enable(sampleID, approving: []) }
        try await a.enable(sampleID, approving: [.readSelection])
        await #expect(throws: ToolboxError.changed) {
            try await old.invoke(name: sampleID, arguments: Data(#"{"index":1,"query":"先试"}"#.utf8))
        }
        await #expect(throws: ToolboxError.changed) {
            try await b.open(inputs: f.inputs, tools: [sampleID], expected: [first])
        }
        let next = try await b.open(inputs: f.inputs, tools: [sampleID])
        let updated = try changing("\"version\": 1", to: "\"version\": 2")
        let second = try await b.install(updated, approving: [.readSelection])
        #expect(second.version == 2 && second.generation != first.generation)
        #expect(await next.usage.closed)
        await #expect(throws: ToolboxError.versionConflict) {
            try await b.install(updated + Data([32]), approving: [.readSelection])
        }
        await #expect(throws: ToolboxError.versionConflict) {
            try await b.install(manifest(), approving: [.readSelection])
        }
        let earlier = try await b.rollback(sampleID, to: 1, approving: [.readSelection])
        #expect(earlier.version == 1 && earlier.generation != first.generation)
        try await b.uninstall(sampleID)
        #expect(try await a.catalog() == ToolRegistry.builtins)
        #expect(try await f.library.excerpt(f.inputs[0], as: .selection(f.inputs)).text == "先试两周")
        let builtins = try await a.open(inputs: f.inputs, tools: ["lifeos_read"])
        try await a.disable("lifeos_read")
        #expect(await builtins.usage.closed)
        await #expect(throws: ToolboxError.permissionDenied) {
            try await b.open(inputs: f.inputs, tools: ["lifeos_read"])
        }
        try await a.enable("lifeos_read", approving: [.readSelection])
        let fresh = try await b.open(inputs: f.inputs, tools: ["lifeos_read"])
        #expect(try await call(fresh, "read", #"{"index":1}"#).status == "exact")
    }
}
