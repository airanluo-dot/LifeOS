import Foundation
import LifeCore
import Testing
@testable import LifeAgent

@Suite("Control Center exchange · history, evidence and import")
struct ExchangeHistoryTests {
    @Test func retryUsesTheSameReceiptWhileASeparateReviewCreatesFreshIdentities() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let store = ControlStore(library: f.library)
        let data = try ControlBundle.study().encoded(as: .yaml)
        let first = try store.reviewImport(data, as: .yaml)
        async let install = store.install(first)
        async let retry = store.install(first)
        let (a, b) = try await (install, retry)
        #expect(a.archive == b.archive)
        #expect(a.agents == b.agents)
        #expect(a.workflows == b.workflows)
        #expect(try await store.agents().count == 3)
        let independent = try await store.install(store.reviewImport(data, as: .yaml))
        #expect(a.archive != independent.archive)
        #expect(Set(a.agents.map(\.object)).isDisjoint(with: independent.agents.map(\.object)))
        #expect(Set(a.workflows.map(\.object)).isDisjoint(with: independent.workflows.map(\.object)))
        let graph = try await store.workflow(independent.workflows[0])
        #expect(graph.links == independent.agents)
        #expect(graph.value.agentIDs == independent.agents.map(\.object))
        #expect(graph.value.edges == first.bundle.workflows[0].edges)
        #expect(try await store.agents().count == 6)
        #expect(try await f.library.check().issueCount == 0)
    }

    @Test func verifiedExportsIncludeOriginalEvidenceButNoLiveForeignObjects() async throws {
        let source = try await ReviewFixture.make()
        let target = try await ReviewFixture.make()
        defer { source.close(); target.close() }
        let scheduler = ControlScheduler(library: source.library)
        let workflow = try await source.study()
        let request = try await scheduler.request(workflow: workflow, inputs: source.inputs)
        let before = try await scheduler.store.bundle(for: request.ref)
        try before.validate()
        let first = try await scheduler.preview(request.ref)
        let waiting = try await scheduler.start(first, approval: first.fullLocalTestGrant)
        let ticket = try await scheduler.preview(waiting.ref)
        let done = try await scheduler.start(ticket, approval: ticket.fullLocalTestGrant)
        try #require(done.value.state == .completed)
        let complete = try await scheduler.store.bundle(for: done.ref, includeOutputs: true)
        try #require(complete.artifacts.count == 7)
        let history = ControlBundle(runs: complete.runs)
        let report = try #require(complete.artifacts.first { $0.record.ref == done.value.steps[6].output })
        let evidence = ControlBundle(artifacts: [report])
        let store = ControlStore(library: target.library)
        let second = try Library(at: target.directory.appendingPathComponent("library.sqlite"))
        for format in ExchangeFormat.allCases {
            let original = try history.encoded(as: format)
            let preview = try store.reviewImport(original, as: format)
            #expect(preview.bundle == history)
            await #expect(throws: ControlFailure.invalidExchange) {
                try await ControlStore(library: second).install(preview)
            }
            let installed = try await store.install(preview)
            #expect(installed.workflows.isEmpty && installed.agents.isEmpty)
            #expect(try await target.library.original(installed.archive) == original)
            #expect(try await store.bundle(for: installed.archive) == history)
            let snapshot = try ControlBundle.decode(evidence.encoded(as: format), as: format)
            let record = try #require(snapshot.artifacts.first?.record)
            for fragment in record.content.fragments {
                let pins = try FindingIndex.sources(for: record.ref(fragment.id), in: record)
                #expect(!pins.isEmpty && Set(pins).isSubset(of: source.inputs))
            }
        }
        #expect(try await store.runs().isEmpty)
        #expect(try await store.agents().isEmpty)
        #expect(try await target.library.list(kind: "artifact").isEmpty)
        #expect(try await target.library.check().issueCount == 0)
        try verifyDamagedHistory(complete, store: store)
        let standalone = try JSONSerialization.jsonObject(with: evidence.encoded(as: .json))
        for (field, value) in [("model", "default"), ("provider", "compatible"), ("facts", "verified")] {
            var damaged = standalone
            let path = "artifacts.0.record.content.fields." + field
            try replace(&damaged, at: path.split(separator: ".")[...], with: value)
            let bytes = try JSONSerialization.data(withJSONObject: damaged)
            #expect(throws: ControlFailure.invalidExchange) { try store.reviewImport(bytes, as: .json) }
        }
        #expect(try await target.library.list(kind: ControlKind.imported).count == 5)
    }

    /// Keep a valid, structurally parseable file. Only the cross-object
    /// consistency checks can detect these substitutions.
    private func verifyDamagedHistory(_ bundle: ControlBundle, store: ControlStore) throws {
        let json = try bundle.encoded(as: .json)
        let tree = try JSONSerialization.jsonObject(with: json)
        let run = try #require(bundle.runs.first)
        let report = try #require(bundle.artifacts.firstIndex { $0.record.ref == run.steps[6].output })
        let selection = try #require(bundle.artifacts.firstIndex { $0.record.kind == "selection" })
        let payload = try #require(bundle.artifacts[report].record.content.payload)
        let duplicate = Data("{\"version\":1,".utf8) + payload.dropFirst()
        let unrelated = try #require(run.steps[0].output)
        let replacement = try JSONSerialization.jsonObject(with: JSONEncoder().encode(unrelated))
        let body = "artifacts.\(report).record.content"
        let substitutions: [(String, Any)] = [
            ("runs.0.steps.3.parentID", run.steps[0].id.uuidString),
            ("runs.0.steps.3.name", "Renamed in transit"),
            ("runs.0.steps.3.kind", "map"),
            ("runs.0.steps.2.output.object", try #require(run.steps[3].output?.object.uuidString)),
            ("runs.0.toolBindings", [] as [String]),
            ("runs.0.receipts", [] as [String]),
            ("runs.0.receipts.0.resultDigest", String(repeating: "0", count: 64)),
            ("runs.0.receipts.0.kind", "human"),
            ("tools", [] as [String]),
            ("tools.0.manifest", bundle.tools[0].manifest + " "),
            ("workflows.0.nodes.0.arguments", #"{"query":"","password":"synthetic"}"#),
            ("workflows.0.nodes.1.arguments", #"{"token":"synthetic"}"#),
            ("workflows.0.nodes.2.inputIndices", [2, 3]),
            ("artifacts.\(selection).record.content.payload", Data("{}".utf8).base64EncodedString()),
            ("\(body).payload", duplicate.base64EncodedString()),
            ("\(body).fragments.0.quote", "Changed"),
            ("\(body).fragments.0.anchor.text.utf16", Int.max),
            ("\(body).fragments.0.anchor.text.length", Int.max),
            ("\(body).links.0.object", UUID().uuidString),
            ("\(body).links.3", replacement),
            ("\(body).fields.runID", UUID().uuidString),
            ("\(body).fields.stepID", run.steps[3].id.uuidString)
        ]
        for (path, value) in substitutions {
            var document = tree
            try replace(&document, at: path.split(separator: ".")[...], with: value)
            let data = try JSONSerialization.data(withJSONObject: document)
            #expect(throws: (any Error).self, "Unexpectedly accepted \(path)") {
                try store.reviewImport(data, as: .json)
            }
        }
    }

    private func replace(_ object: inout Any, at path: ArraySlice<Substring>, with next: Any) throws {
        guard let key = path.first else { object = next; return }
        if var items = object as? [Any], let index = Int(key), items.indices.contains(index) {
            try replace(&items[index], at: path.dropFirst(), with: next)
            object = items
        } else if var fields = object as? [String: Any], var value = fields[String(key)] {
            try replace(&value, at: path.dropFirst(), with: next)
            fields[String(key)] = value
            object = fields
        } else { throw ControlFailure.invalidDefinition }
    }

    @Test func historyCanRetainEarlierPassesAndZeroReceiptFailures() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let scheduler = ControlScheduler(library: f.library)
        let start = WorkflowNode(name: "First", kind: .map, transform: .uniqueLines)
        let loop = WorkflowNode(name: "Again", kind: .loop, inputIndices: [], test: .always,
                                loopStart: start.id, iterations: 3)
        let graph = try await f.graph([start, loop], edges: [WorkflowEdge(from: start.id, to: loop.id, mapping: .output)])
        let request = try await scheduler.request(workflow: graph, inputs: f.inputs)
        let ticket = try await scheduler.preview(request.ref)
        let done = try await scheduler.start(ticket, approval: ticket.fullLocalTestGrant)
        try #require(done.value.steps.map(\.iteration) == [3, 3])
        let complete = try await scheduler.store.bundle(for: done.ref, includeOutputs: true)
        #expect(complete.artifacts.count == 6)
        let roundTrip = try ControlBundle.decode(complete.encoded(as: .zip), as: .zip)
        #expect(complete == roundTrip)
        // A reference port is connected, but the intermediate count carries
        // lineage only. This produces a real failure before any model call.
        let count = WorkflowNode(name: "Count only", kind: .map, inputIndices: [], transform: .firstLine)
        let failing = WorkflowNode(name: "No source", kind: .agent, agentID: UUID(), inputIndices: [])
        let agent = AgentDefinition(id: try #require(failing.agentID), name: "Reader", role: "Review", task: "Review")
        let invalid = try await f.graph([start, count, failing], edges: [
            WorkflowEdge(from: start.id, to: count.id, mapping: .count),
            WorkflowEdge(from: count.id, to: failing.id, mapping: .references)
        ], agents: [agent])
        let next = try await scheduler.request(workflow: invalid, inputs: f.inputs)
        let confirm = try await scheduler.preview(next.ref)
        let partial = try await scheduler.start(confirm, approval: confirm.fullLocalTestGrant)
        #expect(partial.value.state == .partial)
        #expect(partial.value.step(count.id)?.sources == [])
        #expect(partial.value.step(failing.id)?.state == .failed)
        #expect(!partial.value.receipts.contains { $0.nodeID == failing.id })
        let archive = try await scheduler.store.bundle(for: partial.ref, includeOutputs: true)
        let restored = try ControlBundle.decode(archive.encoded(as: .yaml), as: .yaml)
        #expect(restored == archive)
    }

    /// Synthetic model responses, real scheduler, record and package validation.
    @Test func generalDocumentsStayUnverifiedAndDoNotGainCitationsOnImport() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        for format in [AgentOutputFormat.markdown, .json] {
            let body = format == .json ? #"{"status":"draft","steps":[1,2]}"# : "## Draft\n\n- One\n- Two"
            let scheduler = ControlScheduler(library: f.library) { _, check, _ in
                try await check()
                return ModelReply(findings: [], usage: ModelUsage(inputTokens: 50, outputTokens: 8,
                    estimated: true, costUSD: 0, costEstimated: true),
                    receipt: Data("synthetic".utf8), document: body)
            }
            let worker = AgentDefinition(name: "Writer", role: "Write", task: "Draft steps",
                                         profile: ModelProfile(provider: .apple), outputFormat: format)
            let node = WorkflowNode(name: "Draft", kind: .agent, agentID: worker.id)
            let graph = try await f.graph([node], agents: [worker])
            let run = try await scheduler.request(workflow: graph, inputs: [])
            let ticket = try await scheduler.preview(run.ref)
            let done = try await scheduler.start(ticket, approval: ticket.fullLocalTestGrant)
            try #require(done.value.state == .completed)
            let bundle = try await scheduler.store.bundle(for: done.ref, includeOutputs: true)
            let restored = try ControlBundle.decode(bundle.encoded(as: .markdown), as: .markdown)
            let record = try #require(restored.artifacts.first?.record)
            #expect(record.kind == ControlKind.result && record.content.text == body)
            #expect(record.content.fragments.isEmpty && record.content.links.isEmpty)
            #expect(record.content.fields["facts"] == "unverified")
            #expect(record.content.fields["outputFormat"] == format.rawValue)
            var wrongFormat = restored
            wrongFormat.agents[0].outputFormat = .evidence
            #expect(throws: ControlFailure.invalidExchange) { try wrongFormat.validate() }
            if format == .json {
                let archive = ControlBundle(artifacts: restored.artifacts)
                let raw = try JSONSerialization.jsonObject(with: archive.encoded(as: .json))
                for text in ["[]", #"{"a":1,"a":2}"#, #"{"secret":"synthetic"}"#] {
                    var damaged = raw
                    try replace(&damaged, at: ["artifacts", "0", "record", "content", "text"], with: text)
                    let data = try JSONSerialization.data(withJSONObject: damaged)
                    #expect(throws: (any Error).self) { try ControlBundle.decode(data, as: .json) }
                }
            }
        }
    }

    @Test func standaloneExtensionNeedsAnExactManifestButNoActivation() throws {
        let manifest = Data(#"""
        {"format":"org.lifeos.tool","version":4,"api":1,"schema":1,
         "name":"Fixture lines","id":"fixture_lines","operation":"matchingLines",
         "maxResults":2,"caseSensitive":false,"capabilities":["readSelection"]}
        """#.utf8)
        let tool = try ToolDefinition.decode(manifest)
        let agent = AgentDefinition(name: "Reader", role: "Review", task: "Review", tools: [tool.id])
        let node = WorkflowNode(name: "Lines", kind: .tool, agentID: agent.id,
                                tool: tool.id, arguments: #"{"index":1,"query":"周三"}"#)
        let graph = WorkflowDefinition(name: "Search", nodes: [node])
        let bundle = try ControlBundle(agents: [agent], workflows: [graph], tools: [ControlTool(tool)])
        let restored = try ControlBundle.decode(bundle.encoded(as: .csv), as: .csv)
        let item = try #require(restored.tools.first)
        let original = try item.definition()
        #expect(!original.enabled)
        #expect(original.version == 4 && restored.tools.first?.version == 1)
        #expect(try original.manifest() == manifest)
        let incomplete = ControlBundle(agents: [agent], workflows: [graph])
        #expect(throws: ControlFailure.invalidExchange) { try incomplete.validate() }
    }
}
