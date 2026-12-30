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

extension ToolboxTests {
    @Test func validationUsesTheSameScopeAndLimitsAsInvocation() throws {
        let read = try #require(ToolRegistry.builtins.first { $0.id == "lifeos_read" })
        try read.validateArguments(Data(#"{"index":2}"#.utf8), inputCount: 2)
        #expect(throws: ToolboxError.invalidArguments) {
            try read.validateArguments(Data(#"{"index":2}"#.utf8), inputCount: 1)
        }
        let explore = try #require(ToolRegistry.builtins.first { $0.id == "lifeos_explore" })
        try explore.validateArguments(Data(#"{"index":1,"depth":8,"targetIndex":2,"kinds":["cites"]}"#.utf8))
        for bad in [
            #"{"index":1,"depth":9}"#, #"{"index":1,"depth":true}"#,
            #"{"index":1,"kinds":["cites","cites"]}"#, #"{"index":1,"target":"a"}"#,
            #"{"index":1,"direction":"all"}"#, #"{"index":1,"page":0}"#
        ] {
            #expect(throws: ToolboxError.invalidArguments) { try explore.validateArguments(Data(bad.utf8)) }
        }
        let lines = try ToolDefinition.decode(manifest())
        #expect(throws: ToolboxError.invalidArguments) {
            try lines.validateArguments(Data(#"{"index":1,"query":""}"#.utf8))
        }
    }

    @Test func declarativeVariantsAreBoundedAndCannotReadUnselectedSources() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let record = try await f.library.commit([
            .create(kind: "note", content: Content(title: "Test", text: "# A\na α a\n## B\nnot # a heading\nA"))
        ], reason: "synthetic")[0]
        let registry = ToolRegistry(library: f.library)
        #expect(try await registry.checkpoint() == nil)
        let root = registry.catalogRef
        try await f.library.checkConstraints(CommitConstraints(absent: [root.object]))
        var heads = try object(manifest())
        heads["id"] = "org_example_headings"
        heads["operation"] = "headings"
        heads["maxResults"] = 1
        heads["caseSensitive"] = nil
        let outline = try await registry.install(JSONSerialization.data(withJSONObject: heads), approving: [.readSelection])
        let checkpoint = try #require(try await registry.checkpoint())
        #expect(checkpoint.latest == root)
        await #expect(throws: LibraryError.conflict) {
            try await f.library.checkConstraints(CommitConstraints(absent: [root.object]))
        }
        var counts = try object(manifest())
        counts["id"] = "org_example_count"
        counts["operation"] = "countOccurrences"
        counts["maxResults"] = nil
        let frequency = try await registry.install(JSONSerialization.data(withJSONObject: counts), approving: [.readSelection])
        await #expect(throws: LibraryError.conflict) {
            try await f.library.checkConstraints(CommitConstraints(current: [checkpoint]))
        }
        let active = try await registry.open(inputs: [record.ref], tools: [outline.id, frequency.id])
        let lines = try await active.invoke(name: outline.id, arguments: Data(#"{"index":1}"#.utf8))
        #expect(try body(lines)["matches"] as? [String] == ["# A"])
        #expect(try body(lines)["truncated"] as? Bool == true)
        let matches = try await active.invoke(name: frequency.id, arguments: Data(#"{"index":1,"query":"A"}"#.utf8))
        #expect(try body(matches)["count"] as? Int == 6)
        #expect(!matches.text.contains("heading"))
        await #expect(throws: ToolboxError.invalidArguments) {
            try await active.invoke(name: frequency.id, arguments: Data(#"{"index":2,"query":"A"}"#.utf8))
        }
        let status = try await registry.runtime()
        #expect(status.first { $0.id == frequency.id }?.openSessions == 1)
        #expect(status.first { $0.id == outline.id }?.activeRequests == 0)
        await registry.revokeAll()
        #expect(try await registry.runtime().allSatisfy { $0.openSessions == 0 })
    }

    @Test func restoredCatalogCanBeReviewedButOldGrantsAreNotRecovered() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let registry = ToolRegistry(library: f.library)
        let tool = try await registry.install(manifest(), approving: [.readSelection])
        let parent = try #require(try await registry.checkpoint())
        #expect(await f.library.resolve(parent, as: .selection([parent])) == .unavailable)
        #expect(try await f.library.original(parent) == manifest())
        let session = try await registry.open(inputs: [f.inputs[0]], tools: [tool.id], expected: [tool])
        let archive = f.directory.appendingPathComponent("Tools.lifeos")
        try await f.library.export(to: archive)
        let copy = try await Library.restore(from: archive, to: f.directory.appendingPathComponent("restored.sqlite"))
        let other = ToolRegistry(library: copy)
        #expect(try await other.runtime().allSatisfy { $0.openSessions == 0 })
        #expect(try await other.catalog().last == tool)
        #expect(try await copy.original(parent) == manifest())
        try await registry.uninstall(tool.id)
        #expect(await session.usage.closed)
        #expect(try await copy.check().issueCount == 0)
        #expect(try await f.library.read(f.inputs[0]) == f.audio)
        let oldRecord = try await f.library.read(parent)
        #expect(oldRecord.content.fields["action"] == "install")
    }
}

extension ToolboxTests {
    @Test func erasingDisabledCatalogCannotReviveAnInitialGrant() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let owner = ToolRegistry(library: f.library)
        let client = ToolRegistry(library: try Library(at: f.directory.appendingPathComponent("library.sqlite")))
        let first = try await client.snapshotCatalog()
        #expect(first.ref == nil)
        let session = try await client.open(inputs: f.inputs, tools: ["lifeos_read"], reviewed: first)
        try await owner.disable("lifeos_read")
        let disabled = try #require(try await owner.checkpoint())
        try await f.library.setTrashed(disabled, true)
        let plan = try await f.library.previewEmptyTrash()
        try #require(plan.items.map(\.object) == [owner.catalogRef.object])
        try await f.library.emptyTrash(confirming: plan)
        #expect(await f.library.resolve(owner.catalogRef) == .deleted)
        await #expect(throws: ToolboxError.changed) {
            try await call(session, "read", #"{"index":1}"#)
        }
        #expect(await session.usage.closed)
        await #expect(throws: ToolboxError.changed) {
            try await client.open(inputs: f.inputs, tools: ["lifeos_read"], reviewed: first)
        }
        #expect(try await f.library.read(f.claim.ref) == f.claim)
    }

    @Test func restoringCatalogBytesCannotRestoreCrossProcessSessionOrReview() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let owner = ToolRegistry(library: f.library)
        let client = ToolRegistry(library: try Library(at: f.directory.appendingPathComponent("library.sqlite")))
        let item = try await owner.install(manifest(), approving: [.readSelection])
        let reviewed = try await client.snapshotCatalog()
        let original = try #require(reviewed.ref)
        let session = try await client.open(inputs: f.inputs, tools: [item.id], expected: [item], reviewed: reviewed)
        try await owner.disable(item.id)
        let disabled = try #require(try await owner.checkpoint())
        let replacement = try await f.library.restoreRevision(original, replacing: disabled)
        #expect(replacement.ref != original)
        #expect(try await client.catalog().contains(item))
        #expect(try await client.runtime().allSatisfy { $0.openSessions == 0 })
        await #expect(throws: ToolboxError.changed) {
            try await session.invoke(name: item.id, arguments: Data(#"{"index":1,"query":"先试"}"#.utf8))
        }
        #expect(await session.usage.closed)
        await #expect(throws: ToolboxError.changed) {
            try await client.open(inputs: f.inputs, tools: [item.id], expected: [item], reviewed: reviewed)
        }
        let renewed = try await client.snapshotCatalog()
        let fresh = try await client.open(inputs: f.inputs, tools: [item.id], reviewed: renewed)
        let response = try await fresh.invoke(name: item.id, arguments: Data(#"{"index":1,"query":"先试"}"#.utf8))
        #expect(response.references == [f.inputs[0]])
    }
}

extension ToolboxTests {
    @Test func portableToolPackagesExtractInertDeclarationsWithoutImportingOtherObjects() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let registry = ToolRegistry(library: f.library)
        let item = try await registry.install(manifest(), approving: [.readSelection])
        let second = try ToolDefinition.decode(changing(sampleID, to: "fixture_second"))
        let graph = try ControlBundle.study()
        let mixed = try ControlBundle(agents: graph.agents, workflows: graph.workflows,
                                      tools: [ControlTool(ToolRegistry.builtins[0]), ControlTool(item), ControlTool(second)])
        let checkpoint = try await registry.checkpoint()
        for format in ExchangeFormat.allCases {
            let package = try ToolExchange.encode(item, as: format)
            let tools = try ToolExchange.candidates(package, as: format)
            #expect(tools.count == 1)
            #expect(!tools[0].enabled && tools[0].generation == nil)
            #expect(try tools[0].manifest() == manifest())
            if format == .json { #expect(try package == manifest()) }
            let candidates = try ToolExchange.candidates(mixed.encoded(as: format), as: format)
            #expect(candidates.map(\.id) == [item.id, second.id])
            #expect(candidates.allSatisfy { !$0.enabled && $0.generation == nil })
        }
        #expect(try await registry.checkpoint() == checkpoint)
        #expect(try await registry.catalog().filter { !$0.isBuiltin } == [item])
        #expect(try await f.library.list(kind: ControlKind.imported).isEmpty)
        #expect(throws: ToolboxError.permissionDenied) {
            try ToolExchange.candidates(ToolRegistry.builtins[0].manifest(), as: .json)
        }
    }
}

extension ToolboxTests {
    @Test func modelUsesFiniteRelationMetadataWhileMCPPreservesTheApprovedEdge() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let foreign = "https://example.invalid/UNREVIEWED"
        let relation = Edge(from: f.claim.ref, to: f.inputs[0], kind: foreign, status: "PRIVATE METADATA")
        let citation = Edge(from: f.inputs[0], to: f.inputs[1], kind: "cites", status: "verified")
        let edges = try await f.library.commit([
            .create(kind: "relation", content: Content(title: "INTERNAL", edge: relation)),
            .create(kind: "relation", content: Content(title: "INTERNAL", edge: citation))
        ], reason: "synthetic")
        let registry = ToolRegistry(library: f.library)
        let session = try await registry.open(inputs: f.inputs + edges.map(\.ref),
                                              tools: ["lifeos_neighbors", "lifeos_explore"])
        let projected = try await call(session, "neighbors", #"{"index":3,"direction":"outgoing"}"#)
        let row = try #require((try body(projected)["items"] as? [Fields])?.first)
        #expect(row["kind"] as? String == "other")
        #expect(row["verification"] as? String == "unverified")
        let resultPath = try await call(session, "explore", #"{"index":3,"targetIndex":2,"direction":"outgoing"}"#)
        let path = try #require(try body(resultPath)["path"] as? [Fields])
        #expect(path.compactMap { $0["kind"] as? String } == ["other", "cites"])
        #expect(path.compactMap { $0["verification"] as? String } == ["unverified", "verified"])
        for item in [projected, resultPath] {
            #expect(!item.text.contains("lifeos:"))
            #expect(!item.text.contains("example.invalid"))
            #expect(!item.text.contains("PRIVATE"))
            #expect(!item.references.contains(f.secret.ref))
        }
        let arguments: Fields = ["ref": f.claim.ref.url.absoluteString, "direction": "outgoing"]
        let frame = try rpc(1, "tools/call", ["name": "lifeos_neighbors", "arguments": arguments])
        let raw = try #require(await session.handle(frame))
        let result = try #require(try object(raw)["result"] as? Fields)
        let payload = try #require(result["structuredContent"] as? Fields)
        let wire = try #require((payload["items"] as? [Fields])?.first)
        #expect(wire["kind"] as? String == foreign)
        #expect(wire["verification"] as? String == relation.status)
    }
}
