import Foundation
import LifeCore
import Testing
@testable import LifeAgent

@Suite("Control Center · measured prices and independent token reservations")
struct ControlPricingTests {
    @Test func failedPaidReplyRetainsReportedChargeWithoutInventingTokensOrAnArtifact() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let profile = ModelProfile(provider: .compatible, endpoint: "https://api.example.org/v1", model: "synthetic",
                                   inputUSDPerMillion: 1, outputUSDPerMillion: 2)
        let agent = AgentDefinition(name: "Review", role: "review", task: "cite", profile: profile,
                                    environment: AgentEnvironment(allowRemote: true))
        let node = WorkflowNode(name: "Read", agentID: agent.id)
        let graph = try await f.graph([node], budget: .init(maxCostUSD: 0.01), agents: [agent])
        let host = ControlScheduler(library: f.library) { _, check, _ in
            try await check()
            throw ModelError(.invalidResponse, reportedCostUSD: 0.25)
        }
        let run = try await host.request(workflow: graph, inputs: f.inputs)
        let ticket = try await host.preview(run.ref)
        var grant = ticket.fullLocalTestGrant
        grant.requestRemoteApproval = true
        let result = try await host.start(ticket, approval: grant, confirm: { _ in true })
        let receipt = try #require(result.value.receipts.first)
        #expect(receipt.state == .failed && receipt.error == "invalidResponse")
        #expect(receipt.usage == ModelUsage(inputTokens: 0, outputTokens: 0, estimated: true,
                                           costUSD: 0.25, costEstimated: false))
        #expect(receipt.holdsTokenReservation && receipt.reservedTokens > 0)
        #expect(result.value.outputs.isEmpty && result.value.spend.tokens == receipt.reservedTokens)
        let usage = ControlUsage(result.value)
        #expect(usage.models.first?.reportedCost == 0.25 && usage.models.first?.estimatedCost == nil)
        #expect(usage.models.first?.reservedTokens == receipt.reservedTokens)
        #expect(usage.blockedByBudget && usage.unresolved.isEmpty)
        let next = ControlScheduler(library: f.library)
        await #expect(throws: ControlFailure.budgetExceeded) { try await next.preview(result.ref) }
    }

    @Test func interruptedPaidReplyStillRequiresReconciliationAndHoldsBudget() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let profile = ModelProfile(provider: .compatible, endpoint: "https://api.example.org/v1", model: "synthetic",
                                   inputUSDPerMillion: 1, outputUSDPerMillion: 2)
        let agent = AgentDefinition(name: "Review", role: "review", task: "cite", profile: profile,
                                    environment: AgentEnvironment(allowRemote: true))
        let node = WorkflowNode(name: "Read", agentID: agent.id)
        let graph = try await f.graph([node], budget: .init(maxCostUSD: 1), agents: [agent])
        let host = ControlScheduler(library: f.library) { _, check, _ in
            try await check()
            throw ModelError(.outcomeUnknown, reportedCostUSD: 0.25)
        }
        let run = try await host.request(workflow: graph, inputs: f.inputs)
        let ticket = try await host.preview(run.ref)
        var grant = ticket.fullLocalTestGrant
        grant.requestRemoteApproval = true
        let result = try await host.start(ticket, approval: grant, confirm: { _ in true })
        let receipt = try #require(result.value.receipts.first)
        #expect(result.value.state == .reconciling && receipt.state == .unknown)
        #expect(receipt.usage?.costUSD == 0.25 && receipt.usage?.costEstimated == false)
        #expect(receipt.holdsTokenReservation && result.value.outputs.isEmpty)
        let usage = ControlUsage(result.value)
        #expect(usage.unresolved == [receipt.id] && usage.models.first?.reportedCost == 0.25)
        await #expect(throws: ControlFailure.reconciliationRequired) { try await host.preview(result.ref) }
    }

    @Test func neverDispatchedRequestDoesNotRecordASyntheticClaimedCharge() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let profile = ModelProfile(provider: .compatible, endpoint: "https://api.example.org/v1", model: "synthetic",
                                   inputUSDPerMillion: 1, outputUSDPerMillion: 2)
        let agent = AgentDefinition(name: "Review", role: "review", task: "cite", profile: profile,
                                    environment: AgentEnvironment(allowRemote: true))
        let node = WorkflowNode(name: "Read", agentID: agent.id)
        let graph = try await f.graph([node], budget: .init(maxCostUSD: 0.01), agents: [agent])
        let host = ControlScheduler(library: f.library) { _, _, _ in
            // The host's authorization boundary was deliberately never crossed.
            throw ModelError(.invalidResponse, reportedCostUSD: 0.25)
        }
        let run = try await host.request(workflow: graph, inputs: f.inputs)
        let ticket = try await host.preview(run.ref)
        var grant = ticket.fullLocalTestGrant
        grant.requestRemoteApproval = true
        let result = try await host.start(ticket, approval: grant, confirm: { _ in true })
        let receipt = try #require(result.value.receipts.first)
        #expect(receipt.state == .notSent && receipt.usage == nil)
        #expect(result.value.outputs.isEmpty && ControlUsage(result.value).models.isEmpty)
        #expect(result.value.spend == ControlSpend([]))
    }

    @Test func missingCountersDoNotDiscardAnOverBudgetCharge() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let profile = ModelProfile(provider: .compatible, endpoint: "https://api.example.org/v1", model: "synthetic",
                                   inputUSDPerMillion: 1, outputUSDPerMillion: 2)
        let agent = AgentDefinition(name: "Review", role: "review", task: "cite", profile: profile,
                                    environment: AgentEnvironment(allowRemote: true))
        let node = WorkflowNode(name: "Read", agentID: agent.id)
        let graph = try await f.graph([node], budget: .init(maxCostUSD: 0.01), agents: [agent])
        let host = ControlScheduler(library: f.library) { _, check, _ in
            try await check()
            return ModelReply(findings: [ModelFinding(statement: "The sample identifies a limited trial.", citations: [1])],
                              toolCalls: [], usage: ModelUsage(inputTokens: 50, outputTokens: 8, estimated: true,
                                                              costUSD: 0.25, costEstimated: false),
                              receipt: Data("synthetic".utf8))
        }
        let run = try await host.request(workflow: graph, inputs: f.inputs)
        let ticket = try await host.preview(run.ref)
        var grant = ticket.fullLocalTestGrant
        grant.requestRemoteApproval = true
        let result = try await host.start(ticket, approval: grant, confirm: { _ in true })
        #expect(result.value.error == "budgetExceeded")
        #expect(result.value.outputs.isEmpty && result.value.receipts.count == 1)
        let receipt = try #require(result.value.receipts.first)
        #expect(receipt.state == .failed && receipt.usage?.costEstimated == false)
        #expect(receipt.holdsTokenReservation && receipt.reservedTokens > 58)
        #expect(result.value.spend.tokens == receipt.reservedTokens)
        #expect(result.value.spend.costUSD == 0.25 && !result.value.spend.unknownCost)
        let next = ControlScheduler(library: f.library)
        await #expect(throws: ControlFailure.budgetExceeded) { try await next.preview(result.ref) }
    }

    @Test func aReportedOverageStopsParallelWorkAtTheLastDeliveryCheck() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let db = f.library
        let store = ControlStore(library: db)
        func worker(_ name: String) -> AgentDefinition {
            let profile = ModelProfile(provider: .compatible, endpoint: "https://api.example.org/v1", model: name,
                                       inputUSDPerMillion: 1, outputUSDPerMillion: 2)
            return AgentDefinition(name: name, role: "review", task: "cite", profile: profile,
                                   environment: AgentEnvironment(allowRemote: true))
        }
        let first = worker("costly"), second = worker("waiting")
        let graph = try await f.graph([first, second].map { WorkflowNode(name: $0.name, agentID: $0.id) },
                                     budget: .init(maxCostUSD: 0.1, parallelism: 2), agents: [first, second])
        let host = ControlScheduler(library: db) { request, check, _ in
            // Both reservations exist. The second transport is still waiting
            // on a precondition when the first provider reports the new price.
            let expensive = request.profile.model == "costly"
            let end = ContinuousClock.now.advanced(by: .seconds(15))
            while true {
                let saved = try await store.runs(limit: 1)
                let calls = saved.first?.value.receipts ?? []
                if calls.count == 2 && (expensive || calls.contains { $0.error == "budgetExceeded" }) { break }
                guard ContinuousClock.now < end else { throw ControlFailure.timedOut }
                try await Task.sleep(for: .milliseconds(10))
            }
            try await check()
            #expect(expensive)
            return ModelReply(findings: [ModelFinding(statement: "A limited trial.", citations: [1])],
                              usage: ModelUsage(inputTokens: 25, outputTokens: 5, estimated: false,
                                                costUSD: 0.25, costEstimated: false),
                              receipt: Data("synthetic".utf8))
        }
        let run = try await host.request(workflow: graph, inputs: f.inputs)
        let ticket = try await host.preview(run.ref)
        var grant = ticket.fullLocalTestGrant
        grant.requestRemoteApproval = true
        let result = try await host.start(ticket, approval: grant, confirm: { _ in true })
        let calls = result.value.receipts
        #expect(calls.count == 2 && calls.allSatisfy { $0.error == "budgetExceeded" })
        #expect(calls.first { $0.name == "waiting" }?.state == .notSent)
        #expect(calls.first { $0.name == "costly" }?.state == .failed)
        let usage = ControlUsage(result.value)
        #expect(usage.models.count == 1 && usage.models.first?.id.model == "costly")
        #expect(usage.blockedByBudget && usage.spend.tokens == 30 && usage.spend.modelCalls == 1)
        #expect(usage.unresolved.isEmpty && usage.spend.costUSD == 0.25 && result.value.outputs.isEmpty)
    }

    @Test func estimatesCannotReleaseTheHoldAndDeclinedRequestsAreFree() throws {
        var receipt = ControlReceipt(id: UUID(), nodeID: UUID(), attempt: 1, kind: .model, name: "synthetic",
                                     provider: .compatible, fingerprint: String(repeating: "a", count: 64), startedMS: 1,
                                     inputBytes: 100, reservedTokens: 1024, reservedCostUSD: 0.125, external: true,
                                     state: .completed)
        receipt.usage = ModelUsage(inputTokens: 32, outputTokens: 10, estimated: true, costUSD: 0.03125, costEstimated: false)
        #expect(receipt.budgetCostUSD == 0.125 && receipt.budgetTokens == 1024)
        receipt.usage = ModelUsage(inputTokens: 32, outputTokens: 10, estimated: false, costUSD: 0.03125, costEstimated: true)
        #expect(receipt.budgetCostUSD == 0.03125 && receipt.budgetTokens == 42)
        receipt.usage = ModelUsage(inputTokens: 32, outputTokens: 10, estimated: false, costUSD: nil, costEstimated: false)
        #expect(ControlSpend([receipt]).unknownCost)
        #expect(throws: ControlFailure.budgetExceeded) {
            try ControlSpend([receipt]).check(.init(maxCostUSD: 1))
        }
        receipt.usage = nil
        receipt.state = .unknown
        #expect(receipt.budgetCostUSD == 0.125 && receipt.holdsTokenReservation)
        for state in [CallState.denied, .notSent] {
            receipt.state = state
            #expect(ControlSpend([receipt]) == ControlSpend([]))
            #expect(receipt.budgetCostUSD == 0 && receipt.budgetTokens == 0 && !receipt.holdsTokenReservation)
        }
    }
}
