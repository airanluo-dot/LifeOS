import Foundation
import LifeCore

public enum StepState: String, Codable, Sendable, CaseIterable {
    case queued, running, awaitingApproval, waitingExternal, reconciling, completed, skipped, failed, cancelled, paused
    public var finished: Bool { self == .completed || self == .skipped }
}

public enum CallState: String, Codable, Sendable {
    case reserved, completed, failed, unknown, confirmed, notSent, denied
}

public enum CallKind: String, Codable, Sendable {
    case model, tool, comparison, transform, organization, human
}

/// Receipts bind exact request bytes to an attempt, without copying prompts,
/// model reasoning, bearer material or response bodies into the execution log.
public struct ControlReceipt: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let nodeID: UUID
    public let attempt: Int
    public let kind: CallKind
    public let name: String
    public let provider: ModelProvider?
    public let fingerprint: String
    public let startedMS: Int64
    public let inputBytes: Int
    public let reservedTokens: Int
    public let reservedCostUSD: Double?
    public let external: Bool
    public internal(set) var state: CallState
    public internal(set) var finishedMS: Int64?
    public internal(set) var outputBytes: Int?
    public internal(set) var resultDigest: String?
    public internal(set) var usage: ModelUsage?
    public internal(set) var error: String?
    public internal(set) var httpStatus: Int?
    public internal(set) var retryMS: Int64?

    public var unresolved: Bool { external && (state == .reserved || state == .unknown) }

    /// Reservations constrain later work. They are never presented as a bill.
    public var countsAgainstBudget: Bool { state != .denied && state != .notSent }
    public var holdsTokenReservation: Bool { kind == .model && countsAgainstBudget && usage?.estimated != false }
    public var budgetTokens: Int {
        guard kind == .model, countsAgainstBudget else { return 0 }
        guard let usage, !usage.estimated else { return reservedTokens }
        return usage.inputTokens + usage.outputTokens
    }

    /// Token counts and money have independent provenance. Missing counters
    /// cannot hide a provider's higher charge, or free any part of the hold.
    public var budgetCostUSD: Double? {
        guard kind == .model, countsAgainstBudget else { return 0 }
        guard let usage else { return reservedCostUSD }
        if !usage.estimated { return usage.costUSD }
        if let reservedCostUSD { return max(reservedCostUSD, usage.costUSD ?? 0) }
        return usage.costEstimated ? nil : usage.costUSD
    }

    func validate() throws {
        guard (1...512).contains(attempt), validTitle(name, limit: 512), fingerprint.utf8.count == 64,
              (0...67_108_864).contains(inputBytes), (0...16_777_216).contains(reservedTokens),
              (0...67_108_864).contains(outputBytes ?? 0),
              (0...1_000_000_000_000).contains(reservedCostUSD ?? 0),
              (0...1_000_000_000_000).contains(usage?.costUSD ?? 0),
              (0...16_777_216).contains(usage?.inputTokens ?? 0),
              (0...16_777_216).contains(usage?.outputTokens ?? 0),
              !external || kind == .model, !external || provider == .lmStudio || provider == .compatible,
              (error ?? "").utf8.count <= 128
        else { throw ControlFailure.invalidRun }
    }
}

public struct StepRun: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public let kind: NodeKind
    public let parentID: UUID?
    public internal(set) var state: StepState = .queued
    public internal(set) var attempt = 0
    public internal(set) var iteration = 1
    public internal(set) var startedMS: Int64?
    public internal(set) var finishedMS: Int64?
    public internal(set) var branch: Bool?
    public internal(set) var output: Reference?
    public internal(set) var feedback: Reference?
    public internal(set) var feedbackInputs = [Reference]()
    /// The references produced by the operation, in its original result order.
    public internal(set) var sources = [Reference]()
    /// Upper bound of original inputs contributing to the operation, including upstream data.
    public internal(set) var lineage = [Reference]()
    public internal(set) var error: String?

    init(_ node: WorkflowNode) {
        id = node.id
        name = node.name
        kind = node.kind
        parentID = node.parentID
    }

    mutating func reset(nextPass: Bool) {
        state = .queued
        if nextPass { iteration += 1; feedback = nil; feedbackInputs = [] }
        startedMS = nil
        finishedMS = nil
        branch = nil
        output = nil
        sources = []
        lineage = []
        error = nil
    }
}

/// Server usage can be absent or estimated. In both cases the entire reservation
/// remains charged. Only measured usage below the ceiling releases spare capacity.
public struct ControlSpend: Codable, Equatable, Sendable {
    public internal(set) var bytes = 0
    public internal(set) var tokens = 0
    public internal(set) var costUSD = 0.0
    public internal(set) var unknownCost = false
    public internal(set) var toolCalls = 0
    public internal(set) var modelCalls = 0

    init(_ receipts: [ControlReceipt]) {
        for item in receipts where item.countsAgainstBudget {
            bytes += item.inputBytes
            if item.kind == .tool { toolCalls += 1 }
            if item.kind != .model { continue }
            modelCalls += 1
            tokens += item.budgetTokens
            if let cost = item.budgetCostUSD { costUSD += cost }
            else { unknownCost = true }
        }
    }

    func check(_ budget: ControlBudget) throws {
        guard bytes <= budget.maxBytes, tokens <= budget.maxTokens,
              toolCalls <= budget.maxToolCalls, modelCalls <= budget.maxModelCalls,
              budget.maxCostUSD.map({ !unknownCost && costUSD <= $0 }) ?? true
        else { throw ControlFailure.budgetExceeded }
    }
}

public struct WorkflowRun: Identifiable, Codable, Sendable, Equatable {
    public let version: Int
    public let id: UUID
    public let name: String
    public let workflow: Reference
    public let inputs: [Reference]
    public let schedule: Reference?
    public let budget: ControlBudget
    public let createdMS: Int64
    public internal(set) var state: RunState
    public internal(set) var steps: [StepRun]
    public internal(set) var receipts: [ControlReceipt]
    public internal(set) var outputs: [Reference]
    public internal(set) var error: String?
    public internal(set) var retryMS: Int64?
    public internal(set) var updatedMS: Int64
    public internal(set) var approvalID: UUID?
    public internal(set) var approvalDigest: String?
    public internal(set) var expiresMS: Int64?
    public internal(set) var approvedTools: [String]
    public internal(set) var toolBindings: [ControlTool] = []
    public internal(set) var attempt: Int
    public var spend: ControlSpend { ControlSpend(receipts) }
    public var pendingApproval: StepRun? { steps.first { $0.state == .awaitingApproval } }
    public var unsettled: [ControlReceipt] { receipts.filter(\.unresolved) }
    public var canRetry: Bool {
        [.paused, .failed, .partial, .waitingExternal, .awaitingApproval].contains(state) &&
            unsettled.isEmpty && !receipts.contains(where: { $0.state == .confirmed })
    }

    init(id: UUID, workflow: SavedWorkflow, inputs: [Reference], schedule: Reference? = nil) {
        version = 1
        self.id = id
        self.name = workflow.value.name
        self.workflow = workflow.ref
        self.inputs = inputs
        self.schedule = schedule
        self.budget = workflow.value.budget
        self.steps = workflow.value.nodes.map(StepRun.init)
        self.receipts = []
        self.outputs = []
        self.createdMS = controlTime()
        updatedMS = createdMS
        state = .awaitingApproval
        approvedTools = []
        attempt = 0
    }

    var links: [Reference] { ([workflow] + inputs + [schedule].compactMap { $0 } + outputs).controlUnique() }

    public func step(_ id: UUID) -> StepRun? { steps.first { $0.id == id } }

    mutating func change(_ id: UUID, _ edit: (inout StepRun) throws -> Void) throws {
        guard let index = steps.firstIndex(where: { $0.id == id }) else { throw ControlFailure.invalidRun }
        try edit(&steps[index])
    }

    func content() throws -> Content {
        let fragments = steps.map { step in
            Fragment(id: step.id, quote: step.name + " · " + step.state.rawValue, anchor: .node(id: step.id))
        }
        var fields = ["control": "1", "state": state.rawValue, "task": "lifeos.workflow.v1",
                      "attempt": String(attempt), "calls": String(receipts.count)]
        fields["error"] = error
        return Content(title: name, text: fragments.map(\.quote).joined(separator: "\n"),
                       fragments: fragments, links: links, fields: fields, payload: try controlData(self))
    }

    func validate(library: UUID) throws {
        guard version == 1, validTitle(name), validPins(inputs, library: library), workflow.fragment == nil,
              workflow.revision != nil, workflow.library == library, (1...128).contains(steps.count),
              (0...512).contains(attempt), outputs.count <= 512, outputs.controlUnique() == outputs,
              outputs.allSatisfy({ $0.library == library && $0.revision != nil && $0.fragment == nil }),
              (error ?? "").utf8.count <= 128, receipts.count <= 1_280,
              Set(receipts.map(\.id)).count == receipts.count, Set(steps.map(\.id)).count == steps.count,
              approvedTools.count <= 1_024, approvedTools.allSatisfy({ validTitle($0, limit: 101) })
        else { throw ControlFailure.invalidRun }
        try budget.validate()
        if let schedule, schedule.library != library || schedule.revision == nil || schedule.fragment != nil {
            throw ControlFailure.invalidRun
        }
        guard toolBindings.count <= 128 else { throw ControlFailure.invalidRun }
        for tool in toolBindings { _ = try tool.definition() }
        let nodes = Set(steps.map(\.id))
        for item in receipts {
            try item.validate()
            guard nodes.contains(item.nodeID) else { throw ControlFailure.invalidRun }
        }
        for step in steps {
            guard validTitle(step.name), (0...512).contains(step.attempt), (1...32).contains(step.iteration),
                  validPins(step.sources, library: library), validPins(step.lineage, library: library),
                  validPins(step.feedbackInputs, library: library), step.feedback.map(outputs.contains) ?? true,
                  Set(step.sources).isSubset(of: step.lineage), step.output.map(outputs.contains) ?? true,
                  (step.state == .completed) == (step.output != nil), step.feedback != nil || step.feedbackInputs.isEmpty,
                  (step.error ?? "").utf8.count <= 128, step.parentID.map(nodes.contains) ?? true
            else { throw ControlFailure.invalidRun }
            var parent = step.parentID
            var seen: Set<UUID> = [step.id]
            while let current = parent {
                guard seen.insert(current).inserted else { throw ControlFailure.invalidRun }
                parent = self.step(current)?.parentID
            }
        }
    }
}

public typealias SavedRun = SavedDefinition<WorkflowRun>

extension ControlStore {
    func decodeRun(_ record: Record) throws -> SavedRun {
        let value = try record.controlValue(WorkflowRun.self, kind: ControlKind.run)
        try value.validate(library: library.id)
        guard value.id == record.id, value.links == record.content.links,
              value.state.rawValue == record.content.fields["state"] else { throw ControlFailure.invalidRun }
        return SavedDefinition(record, value)
    }

    public func run(_ ref: Reference) async throws -> SavedRun { try await decodeRun(library.read(ref)) }

    public func run(_ id: UUID) async throws -> SavedRun {
        try await run(Reference(library: library.id, object: id))
    }

    public func runs(limit: Int = 100, offset: Int = 0) async throws -> [SavedRun] {
        try await library.list(kind: ControlKind.run, limit: limit, offset: offset).map(decodeRun)
    }

    public func history(of run: Reference) async throws -> [SavedRun] {
        try await library.history(run).map(decodeRun)
    }

    /// Read from this exact checkpoint towards the first request. Use next
    /// verbatim to continue, even when a new checkpoint has since committed.
    public func historyPage(of run: Reference, limit: Int = 20) async throws -> RevisionPage<SavedRun> {
        try await library.historyPage(run, limit: limit).map(decodeRun)
    }
}
