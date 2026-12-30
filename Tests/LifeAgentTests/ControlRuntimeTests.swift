import Foundation
import LifeCore
import Testing
@testable import LifeAgent

/// Deterministic responses only for lifecycle fault injection. Real inference
/// runs separately through ProviderLiveTests and Tools/test_control.py.
private actor ControlProbe {
    enum Mode: Sendable { case ok, hold, failOnce(ModelError.Kind), tool, invalidTool, badCitation }
    let mode: Mode
    private(set) var sent: [PreparedModelRequest] = []
    private(set) var peak = 0
    private var blocked: [CheckedContinuation<Void, Never>] = []

    init(_ mode: Mode) { self.mode = mode }

    func release() { for item in blocked { item.resume() }; blocked = [] }

    func wait(for n: Int = 1) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(12))
        while sent.count < n && .now < end { try await Task.sleep(for: .milliseconds(10)) }
        try #require(sent.count >= n)
    }

    func reply(_ request: PreparedModelRequest) async throws -> ModelReply {
        sent.append(request)
        let counted = sent.count
        if case .hold = mode {
            await withCheckedContinuation { continuation in
                blocked.append(continuation)
                peak = max(peak, blocked.count)
            }
        }
        var tools = [ModelToolCall]()
        var citation = 1
        switch mode {
        case .failOnce(let kind) where counted == 1:
            throw ModelError(kind, httpStatus: kind == .rateLimited ? 429 : nil, retryAfterSeconds: kind == .rateLimited ? 90 : nil)
        case .tool where counted == 1: tools = [ModelToolCall(name: "lifeos_read", arguments: Data(#"{"index":1}"#.utf8))]
        case .invalidTool: tools = [ModelToolCall(name: "lifeos_search", arguments: Data(#"{"query":""}"#.utf8))]
        case .badCitation: citation = 99
        default: break
        }
        let rows = tools.isEmpty ? [ModelFinding(statement: "The sample identifies a limited trial.", citations: [citation])] : []
        return ModelReply(findings: rows, toolCalls: tools,
                          usage: ModelUsage(inputTokens: 50, outputTokens: 8, estimated: false,
                                            costUSD: request.profile.usesNetwork ? 0.000066 : 0, costEstimated: true),
                          receipt: Data("synthetic".utf8))
    }

    nonisolated func host(_ db: Library) -> ControlScheduler {
        ControlScheduler(library: db) { [self] request, check, stream in
            try await check()
            stream("synthetic")
            return try await reply(request)
        }
    }
}

private actor ControlConfirmations {
    private(set) var previews = [DeliveryPreview]()
    func confirm(_ preview: DeliveryPreview) -> Bool { previews.append(preview); return true }
}

private func worker(remote: Bool = false, simultaneous: Int = 1, tools: [String] = []) -> AgentDefinition {
    let profile = remote
        ? ModelProfile(provider: .compatible, endpoint: "https://api.example.org/v1", model: "synthetic",
                       inputUSDPerMillion: 1, outputUSDPerMillion: 2)
        : ModelProfile(provider: .apple)
    return AgentDefinition(name: "A", role: "review", task: "cite", profile: profile,
                           environment: AgentEnvironment(allowRemote: remote, concurrency: simultaneous), tools: tools)
}

private func one(_ f: ReviewFixture, _ host: ControlScheduler, _ agent: AgentDefinition,
                 budget: ControlBudget = .init()) async throws -> ControlTicket {
    let node = WorkflowNode(name: "Review", agentID: agent.id, offerTools: !agent.tools.isEmpty)
    let graph = try await f.graph([node], budget: budget, agents: [agent])
    let run = try await host.request(workflow: graph, inputs: f.inputs)
    return try await host.preview(run.ref)
}

private extension ControlTicket {
    var remoteTestGrant: ControlApproval {
        var grant = fullLocalTestGrant
        grant.requestRemoteApproval = true
        return grant
    }
}

@Suite("Control Center · cancellation, concurrency, reservations and reconciliation")
struct ControlRuntimeTests {

    @Test func composingInFlightCopiesKeepsProviderReservationAndRequiresReconciliation() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let db = f.library, archive = f.directory.appendingPathComponent("in-flight")
        // The provider boundary runs after reservation, before settlement.
        // Snapshot that actual checkpoint without contacting a network service.
        let host = ControlScheduler(library: db) { _, validate, _ in
            try await validate()
            try await db.export(to: archive)
            throw ModelError(.outcomeUnknown)
        }
        let ticket = try await one(f, host, worker(remote: true))
        let original = try await host.start(ticket, approval: ticket.remoteTestGrant, confirm: { _ in true })
        let call = try #require(original.value.unsettled.first)
        #expect(call.state == .unknown && call.external)

        let combined = try await Library.compose(from: [archive, archive], to: f.directory.appendingPathComponent("combined"))
        let routes = try await combined.migrationCandidates(for: original.ref.latest)
        #expect(Set(routes.map(\.object)).count == 2)
        let probe = ControlProbe(.ok), proof = Data("Synthetic provider confirmed execution".utf8)
        let recovered = probe.host(combined)
        for route in routes {
            let running = try await recovered.store.run(route)
            #expect(running.value.state == .running && running.value.unsettled.first?.state == .reserved)
            #expect(running.value.approvalDigest == original.value.approvalDigest)
            await #expect(throws: ControlFailure.reconciliationRequired) { try await recovered.preview(running.ref) }
            let paused = try await recovered.recover(running.ref)
            let pending = try #require(paused.value.unsettled.first)
            #expect(paused.value.state == .reconciling && pending.state == .unknown)
            #expect(pending.id == call.id && pending.fingerprint == call.fingerprint)
            await #expect(throws: ControlFailure.reconciliationRequired) { try await recovered.preview(paused.ref) }
            await #expect(throws: ControlFailure.wrongReceipt) {
                try await recovered.reconcile(paused.ref, operation: pending.id, fingerprint: "wrong",
                                              performed: true, proof: proof)
            }
            let settled = try await recovered.reconcile(paused.ref, operation: call.id, fingerprint: call.fingerprint,
                                                        performed: true, proof: proof)
            #expect(settled.value.state == .cancelled && settled.value.outputs.isEmpty)
            #expect(settled.value.receipts.last?.resultDigest == digest(proof))
            await #expect(throws: ControlFailure.blocked) { try await recovered.preview(settled.ref) }
        }
        #expect(await probe.sent.isEmpty)
        #expect(try await host.store.run(original.id).ref == original.ref)
        #expect(try await combined.check().issueCount == 0)
    }

    @Test func separateHostRecoveryInterruptsUndecidedProviderWithoutPublishing() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let service = ControlProbe(.hold)
        let engine = service.host(f.library)
        let ticket = try await one(f, engine, worker(remote: true))
        let job = Task { try await engine.start(ticket, approval: ticket.remoteTestGrant, confirm: { _ in true }) }
        let fallback = Task { try await Task.sleep(for: .seconds(15)); await service.release() }
        defer { fallback.cancel() }
        try await service.wait()
        let peer = ControlScheduler(library: try Library(at: f.directory.appendingPathComponent("library.sqlite")))
        let current = try await peer.store.run(ticket.run.id)
        #expect(current.value.state == .running)
        let operation = try #require(current.value.unsettled.first)
        let stopped = try await peer.recover(current.ref)
        #expect(stopped.value.state == .reconciling)
        #expect(stopped.value.unsettled.first?.id == operation.id)
        await #expect(throws: ControlFailure.reconciliationRequired) { try await peer.preview(stopped.ref) }
        let start = ContinuousClock.now
        let observed = try await job.value
        #expect(start.duration(to: .now) < .seconds(10))
        #expect(observed.ref == stopped.ref && observed.value == stopped.value)
        await service.release()
        #expect(try await peer.store.run(ticket.run.id).ref == stopped.ref)
        #expect(try await f.library.list(kind: "artifact").isEmpty)
        #expect(await service.sent.count == 1)
    }

    @Test func secondWriterRevocationCancelsAnUncooperativeLocalOperation() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let service = ControlProbe(.hold)
        let engine = service.host(f.library)
        let ticket = try await one(f, engine, worker())
        let job = Task { try await engine.start(ticket, approval: ticket.fullLocalTestGrant) }
        let fallback = Task { try await Task.sleep(for: .seconds(15)); await service.release() }
        defer { fallback.cancel() }
        try await service.wait()
        let peer = try Library(at: f.directory.appendingPathComponent("library.sqlite"))
        var next = f.audio.content
        next.fields["memory"] = "quarantined"
        try await peer.commit([.revise(base: f.audio.ref, content: next)], reason: "owner withdrew approval")
        let started = ContinuousClock.now
        let stopped = try await job.value
        #expect(started.duration(to: .now) < .seconds(10))
        #expect(stopped.value.state == .paused)
        #expect(stopped.value.outputs.isEmpty)
        #expect(stopped.value.receipts.allSatisfy { $0.state == .failed })
        await service.release()
        #expect(try await f.library.list(kind: "artifact").isEmpty)
        await #expect(throws: (any Error).self) { try await engine.preview(stopped.ref) }
    }

    @Test func countAndTextEdgesDoNotImplicitlyExposeThePredecessorsRawInputs() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let a = worker()
        let first = WorkflowNode(name: "count-only scope", kind: .map, inputIndices: [1], transform: .count)
        let second = WorkflowNode(name: "value only", kind: .map, inputIndices: [3], transform: .count)
        let last = WorkflowNode(name: "separately approved", agentID: a.id, inputIndices: [2])
        let edges = [WorkflowEdge(from: first.id, to: last.id, mapping: .count),
                     WorkflowEdge(from: second.id, to: last.id, mapping: .output)]
        let flow = try await f.graph([first, second, last], edges: edges, agents: [a])
        let service = ControlProbe(.ok)
        let engine = service.host(f.library)
        let run = try await engine.request(workflow: flow, inputs: f.inputs)
        let ticket = try await engine.preview(run.ref)
        let done = try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(done.value.state == .completed)
        let call = try #require(await service.sent.first)
        #expect(call.request.inputs.map(\.text) == ["周三晚复习"])
        #expect(call.request.toolResults == ["1", "1"])
        #expect(done.value.step(last.id)?.sources == [f.inputs[1]])
        #expect(Set(done.value.step(last.id)?.lineage ?? []) == Set(f.inputs))
        let body = String(decoding: call.payload, as: UTF8.self)
        #expect(!body.contains("先试两周") && !body.contains("我决定每周三晚长期复习"))
    }

    @Test func literalCitationsRequireTheExactSourceAndOriginalOrder() async throws {
        let items = [ReviewInput(index: 1, kind: "audio", text: "先试两周"),
                     ReviewInput(index: 2, kind: "pdf", text: "周三晚复习"),
                     ReviewInput(index: 3, kind: "claim", text: "未核实的主张")]
        let audio = ModelFinding(statement: "两周", citations: [1])
        let pdf = ModelFinding(statement: "周三晚复习", citations: [2])
        try ReviewPrompt.validateQuotes([audio, pdf], inputs: items)
        for rejected in [[pdf, audio], [audio], [audio, ModelFinding(statement: "先试两周", citations: [2])],
                         [ModelFinding(statement: "这周三晚", citations: [1]), pdf],
                         [audio, ModelFinding(statement: "周三晚复习", citations: [1, 2])]] {
            #expect(throws: ReviewError.invalidResponse) { try ReviewPrompt.validateQuotes(rejected, inputs: items) }
        }
    }

    @Test func parallelismAcrossRootsAndOrderedDependents() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let service = ControlProbe(.hold), a = worker(simultaneous: 2)
        let host = service.host(f.library)
        let left = WorkflowNode(name: "Left", agentID: a.id, inputIndices: [1])
        let right = WorkflowNode(name: "Right", agentID: a.id, inputIndices: [2])
        let end = WorkflowNode(name: "Collect", kind: .organize, parentID: left.id, inputIndices: [])
        let workflow = try await f.graph([left, right, end], edges: [
            WorkflowEdge(from: left.id, to: end.id, mapping: .references),
            WorkflowEdge(from: right.id, to: end.id, mapping: .references)
        ], agents: [a])
        let run = try await host.request(workflow: workflow, inputs: f.inputs)
        let second = try await host.request(workflow: workflow, inputs: f.inputs)
        let ticket = try await host.preview(run.ref)
        let later = try await host.preview(second.ref)
        let task = Task { try await host.start(ticket, approval: ticket.fullLocalTestGrant) }
        try await service.wait(for: 2)
        let active = try await host.store.run(run.id)
        #expect(active.value.steps.map(\.state) == [.running, .running, .queued])
        let other = Task { try await host.start(later, approval: later.fullLocalTestGrant) }
        let stopAt = ContinuousClock.now.advanced(by: .seconds(10))
        while await host.activeIDs.count < 2 && .now < stopAt { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await host.activeIDs.count == 2)
        #expect(await service.sent.count == 2)
        let stopped = try await host.stop(second.id)
        #expect(stopped.value.state == .cancelled)
        _ = try await other.value
        await service.release()
        let result = try await task.value
        #expect(await service.peak == 2)
        #expect(result.value.state == .completed)
        #expect(result.value.steps.last?.sources == Array(f.inputs.prefix(2)))
        #expect(result.value.spend.tokens == 116)
    }

    @Test func pauseCanResumeButLateCompletionCannotPublish() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let blocked = ControlProbe(.hold)
        let host = blocked.host(f.library)
        let ticket = try await one(f, host, worker())
        let task = Task { try await host.start(ticket, approval: ticket.fullLocalTestGrant) }
        try await blocked.wait()
        let pause = try await host.stop(ticket.run.id, pause: true)
        #expect(pause.value.state == .paused)
        #expect(pause.value.outputs.isEmpty)
        #expect(pause.value.unsettled.isEmpty)
        await blocked.release()
        _ = try await task.value
        let engine = ControlProbe(.ok).host(f.library)
        let retry = try await engine.preview(pause.ref)
        let result = try await engine.start(retry, approval: retry.fullLocalTestGrant)
        #expect(result.value.steps.first?.attempt == 2)
        #expect(result.value.state == .completed)
        #expect(try await f.library.list(kind: "artifact").count == 1)
    }

    @Test func deadlineDoesNotWaitForNoncooperativeModel() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let service = ControlProbe(.hold)
        let engine = service.host(f.library)
        let ticket = try await one(f, engine, worker(), budget: .init(timeoutSeconds: 1))
        let fallback = Task { try await Task.sleep(for: .seconds(8)); await service.release() }
        defer { fallback.cancel() }
        let started = ContinuousClock.now
        let run = try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(started.duration(to: .now) < .seconds(6))
        #expect(run.value.state == .paused)
        #expect(run.value.error == "timedOut")
        await service.release()
        #expect(try await f.library.list(kind: "artifact").isEmpty)
    }

    @Test func networkRequiresPerRequestDecisionAndRejectsEarly() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let service = ControlProbe(.ok)
        let engine = service.host(f.library)
        let ticket = try await one(f, engine, worker(remote: true))
        await #expect(throws: ControlFailure.approvalRequired) {
            try await engine.start(ticket, approval: ticket.fullLocalTestGrant, confirm: { _ in true })
        }
        let retry = try await engine.preview(ticket.run.ref)
        let denied = try await engine.start(retry, approval: retry.remoteTestGrant)
        #expect(denied.value.state == .cancelled)
        #expect(denied.value.receipts.map(\.state) == [.denied])
        #expect(denied.value.spend.modelCalls == 0)
        #expect(await service.sent.isEmpty)
    }

    @Test func realToolSessionIsInvokedOnceBetweenTwoBoundRequests() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let service = ControlProbe(.tool), decisions = ControlConfirmations()
        let engine = service.host(f.library)
        let ticket = try await one(f, engine, worker(remote: true, tools: ["lifeos_read"]))
        let result = try await engine.start(ticket, approval: ticket.remoteTestGrant) { next in await decisions.confirm(next) }
        let previews = await decisions.previews
        let requests = await service.sent
        #expect(result.value.state == .completed)
        #expect(result.value.receipts.map(\.kind) == [.model, .tool, .model])
        #expect(result.value.spend.modelCalls == 2 && result.value.spend.toolCalls == 1)
        #expect(previews.map(\.request.payload) == requests.map(\.payload))
        #expect(Set(previews.map(\.fingerprint)).count == 2)
        let last = try #require(requests.last)
        let text = String(decoding: last.payload, as: UTF8.self)
        #expect(last.request.toolResults.count == 1)
        #expect(!text.contains("PRIVATE") && !text.contains("NEVER") && !text.contains("lifeos://"))
        #expect(!text.contains(f.library.id.uuidString))
        #expect(result.value.spend.costUSD == 0.000132)
    }

    @Test func modelCannotInventToolOrCitation() async throws {
        for mode: ControlProbe.Mode in [.invalidTool, .badCitation] {
            let f = try await ReviewFixture.make()
            defer { f.close() }
            let engine = ControlProbe(mode).host(f.library)
            let ticket = try await one(f, engine, worker(tools: ["lifeos_read"]))
            let result = try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
            #expect(result.value.state == .failed)
            #expect(result.value.outputs.isEmpty)
            #expect(result.value.receipts.map(\.kind) == [.model])
        }
    }

    @Test func concurrentReservationsAndHardCostCapPrecedeDispatch() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let service = ControlProbe(.ok)
        let host = service.host(f.library)
        let a = worker(remote: true, simultaneous: 2)
        let graph = try await f.graph([WorkflowNode(name: "A", agentID: a.id), WorkflowNode(name: "B", agentID: a.id)],
                                      budget: ControlBudget(maxModelCalls: 1), agents: [a])
        let run = try await host.request(workflow: graph, inputs: f.inputs)
        let ticket = try await host.preview(run.ref)
        let result = try await host.start(ticket, approval: ticket.remoteTestGrant, confirm: { _ in true })
        #expect(result.value.state == .partial)
        #expect(result.value.error == "budgetExceeded")
        #expect(await service.sent.count == 1)
        let free = try await one(f, host, worker(remote: true), budget: .init(maxCostUSD: 0))
        let blocked = try await host.start(free, approval: free.remoteTestGrant, confirm: { _ in true })
        #expect(blocked.value.state == .failed)
        #expect(blocked.value.receipts.isEmpty)
        #expect(await service.sent.count == 1)
    }

    @Test func limitResponseDoesNotTriggerAutomaticRetry() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ControlProbe(.failOnce(.rateLimited)).host(f.library)
        let ticket = try await one(f, engine, worker(remote: true))
        let response = try await engine.start(ticket, approval: ticket.remoteTestGrant, confirm: { _ in true })
        #expect(response.value.state == .waitingExternal)
        #expect(response.value.receipts.first?.httpStatus == 429)
        #expect((response.value.retryMS ?? 0) > controlTime())
        await #expect(throws: ControlFailure.rateLimited) { try await engine.preview(response.ref) }
    }

    @Test func uncertainDeliveryNeedsMatchingProofAndNeverReplaysPerformedWork() async throws {
        for performed in [true, false] {
            let f = try await ReviewFixture.make()
            defer { f.close() }
            let service = ControlProbe(.failOnce(.outcomeUnknown))
            let engine = service.host(f.library)
            let ticket = try await one(f, engine, worker(remote: true))
            let pending = try await engine.start(ticket, approval: ticket.remoteTestGrant, confirm: { _ in true })
            #expect(pending.value.state == .reconciling)
            let item = try #require(pending.value.unsettled.first)
            await #expect(throws: ControlFailure.reconciliationRequired) { try await engine.preview(pending.ref) }
            let proof = Data("Synthetic service check".utf8)
            await #expect(throws: ControlFailure.wrongReceipt) {
                try await engine.reconcile(pending.ref, operation: item.id, fingerprint: "wrong", performed: performed, proof: proof)
            }
            let settled = try await engine.reconcile(pending.ref, operation: item.id, fingerprint: item.fingerprint,
                                                      performed: performed, proof: proof)
            #expect(settled.value.state == (performed ? .cancelled : .paused))
            #expect(settled.value.receipts.last?.resultDigest == digest(proof))
            #expect(settled.value.canRetry != performed)
            #expect(await service.sent.count == 1)
        }
    }

    @Test func liveExclusionDuringDeliveryApprovalPreventsSend() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let service = ControlProbe(.ok)
        let host = service.host(f.library)
        let review = try await one(f, host, worker(remote: true))
        let library = f.library, source = f.audio
        let result = try await host.start(review, approval: review.remoteTestGrant) { _ in
            var data = source.content
            data.fields["memory"] = "quarantined"
            try await library.commit([.revise(base: source.ref, content: data)], reason: "exclude")
            return true
        }
        #expect(result.value.state != .completed)
        #expect(result.value.outputs.isEmpty)
        #expect(await service.sent.isEmpty)
    }
}
