import Foundation
import LifeCore
import Testing
@testable import LifeAgent

@Suite("Control Center · composition and original evidence")
struct ControlCompositionTests {
    @Test func laterExclusionStopsBothCopiesOfAPendingAgentEvenWhenOnlyItsMemoryWasWithdrawn() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let old = f.directory.appendingPathComponent("old"), later = f.directory.appendingPathComponent("later")
        let reader = AgentDefinition(name: "Reader", role: "Review", task: "Compare", memory: [f.inputs[0]])
        let gate = WorkflowNode(name: "Approve", kind: .approval, inputIndices: [1])
        let review = WorkflowNode(name: "Review memory", agentID: reader.id, inputIndices: [])
        let graph = try await f.graph([gate, review], edges: [
            WorkflowEdge(from: gate.id, to: review.id, mapping: .orderOnly)
        ], agents: [reader])
        let host = ControlScheduler(library: f.library)
        let created = try await host.request(workflow: graph, inputs: [f.inputs[1]])
        let ticket = try await host.preview(created.ref)
        let pending = try await host.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(pending.value.pendingApproval?.id == gate.id)
        try await f.library.export(to: old)
        var withdrawn = f.audio.content
        withdrawn.fields["memory"] = "excluded"
        try await f.library.commit([.revise(base: f.audio.ref, content: withdrawn)], reason: "exclude")
        try await f.library.export(to: later)

        let db = try await Library.compose(from: [old, later], to: f.directory.appendingPathComponent("merged"))
        let resumed = ControlScheduler(library: db)
        let routes = try await db.migrationCandidates(for: pending.ref)
        #expect(routes.count == 2)
        for route in routes {
            let waiting = try await resumed.store.run(route)
            let input = try #require(waiting.value.inputs.first)
            let graph = try await resumed.store.workflow(waiting.value.workflow)
            let agent = try await resumed.store.agent(#require(graph.links.first))
            let memory = try #require(agent.value.memory.first)
            #expect(try await db.excerpt(input, as: .selection([input])).text == f.pdf.content.fragments[0].quote)
            #expect(try await db.read(memory).content == f.audio.content)
            #expect(await db.resolve(memory, as: .selection([memory])) == .unavailable)
            await #expect(throws: LibraryError.unavailable) { try await resumed.preview(route) }
            #expect(try await resumed.store.run(route.object).ref == route)
        }
        #expect(try await db.check().issueCount == 0)
    }

    @Test func collidingLibrariesKeepBothHistoriesAndEachAgentsOwnPins() async throws {
        let fixture = try await ReviewFixture.make()
        defer { fixture.close() }
        let engine = ControlScheduler(library: fixture.library)
        let memory = fixture.inputs[1]
        let worker = AgentDefinition(name: "Read", role: "Check evidence", task: "Verify the schedule",
                                     tools: ["lifeos_read"], allowed: fixture.inputs, memory: [memory])
        let tool = WorkflowNode(name: "Read one", kind: .tool, agentID: worker.id,
                                tool: "lifeos_read", arguments: #"{"index":1}"#)
        let review = WorkflowNode(name: "Review", agentID: worker.id, parentID: tool.id)
        let collect = WorkflowNode(name: "Selection", kind: .organize, parentID: review.id, inputIndices: [])
        let flow = try await fixture.graph([tool, review, collect], edges: [
            WorkflowEdge(from: tool.id, to: review.id),
            WorkflowEdge(from: review.id, to: collect.id, mapping: .references)
        ], agents: [worker])
        let host = ControlSchedules(scheduler: engine)
        let rule = try await host.register(ControlSchedule(name: "Single", workflow: flow, inputs: fixture.inputs,
                                                           trigger: .once(atMS: 10)))
        try await host.arm(rule.ref)
        let scheduled = try #require(try await host.tick(rule.id, atMS: 12))
        let ticket = try await engine.preview(scheduled.ref)
        let finished = try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(finished.value.state == .completed)
        let before = try await engine.store.bundle(for: finished.ref, includeOutputs: true)
        let oldRefs = try await engine.store.history(of: finished.ref)
        let oldReport = try #require(before.artifacts.first(where: { $0.record.kind == "artifact" })?.record)
        let finding = try #require(oldReport.content.fragments.first)
        let first = fixture.directory.appendingPathComponent("first.lifeos")
        let second = fixture.directory.appendingPathComponent("second.lifeos")
        try await fixture.library.export(to: first)
        try await fixture.library.commit([.create(kind: "note", content: Content(title: "Later"))], reason: "branch")
        try await fixture.library.export(to: second)

        let combined = try await Library.compose(from: [first, second], to: fixture.directory.appendingPathComponent("merged"))
        let store = ControlStore(library: combined)
        let routes = try await combined.migrationCandidates(for: finished.ref)
        #expect(routes.count == 2)
        #expect(await combined.resolve(finished.ref) == .wrongLibrary)
        let memories = try await combined.migrationCandidates(for: memory)
        let findings = try await combined.migrationCandidates(for: oldReport.ref(finding.id))
        let tasks = try await store.schedules()
        #expect(tasks.count == 2)
        var readIDs = Set<UUID>()
        for target in routes {
            let run = try await store.run(target)
            let history = try await store.history(of: target)
            #expect(history.count == oldRefs.count)
            #expect(run.value.receipts == finished.value.receipts)
            let graph = try await store.workflow(run.value.workflow)
            #expect(graph.value.nodes.map(\.id) == [tool.id, review.id, collect.id])
            let actor = try await store.agent(#require(graph.links.first))
            readIDs.insert(actor.id)
            #expect(graph.value.nodes[0].agentID == actor.id)
            #expect(actor.value.allowed == run.value.inputs)
            #expect(actor.value.memory == [run.value.inputs[1]])
            #expect(memories.contains(run.value.inputs[1]))
            #expect(run.value.approvedTools == [actor.id.uuidString + "/lifeos_read"])
            #expect(run.value.steps[0].sources == [run.value.inputs[0]])
            let schedule = try #require(run.value.schedule)
            let advanced = try await store.schedule(schedule.latest)
            #expect(advanced.value.lastRun?.object == target.object)
            #expect(advanced.value.workflow == graph.ref && !advanced.value.enabled)
            let bundle = try await store.bundle(for: target, includeOutputs: true)
            let report = bundle.artifacts[1].record
            let anchor = report.ref(finding.id)
            #expect(findings.contains(anchor))
            let sources = try FindingIndex.sources(for: anchor, in: report)
            #expect(!sources.isEmpty && Set(sources).isSubset(of: run.value.inputs))
            let selection = try CollectionState(restoring: bundle.artifacts[2].record.content)
            #expect(selection.items == run.value.inputs)
            let roundtrip = try ControlBundle.decode(bundle.encoded(as: .zip), as: .zip)
            #expect(roundtrip == bundle)
            let newEngine = ControlScheduler(library: combined)
            // A manually submitted run may not impersonate a scheduled request,
            // even after the schedule and its target have both been remapped.
            await #expect(throws: ControlFailure.duplicate) {
                try await newEngine.request(workflow: graph.ref, inputs: run.value.inputs, id: target.object)
            }
            #expect(try await newEngine.store.run(target.object).ref == target)
            await #expect(throws: ControlFailure.blocked) { try await newEngine.preview(target) }
        }
        #expect(readIDs.count == 2)
        #expect(try await combined.check().issueCount == 0)
        #expect(try await engine.store.bundle(for: finished.ref, includeOutputs: true) == before)
    }
}
