import Foundation
import LifeCore

public struct ToolGrant: Hashable, Sendable, Codable {
    public let agent: UUID
    public let tool: String
    public init(agent: UUID, tool: String) { self.agent = agent; self.tool = tool }
}

/// Non-Codable. The host shows the same material, model and ceilings later bound
/// to an in-memory entry on one scheduler. No data file can provide a ticket.
public struct ControlTicket: Sendable, Identifiable {
    public let id: UUID
    public let run: SavedRun
    public let workflow: SavedWorkflow
    public let agents: [SavedAgent]
    public let tools: [ToolDefinition]
    public let catalogRevision: Reference?
    public let requiredTools: Set<ToolGrant>
    public let offeredTools: Set<ToolGrant>
    public let excerpts: [Excerpt]
    public let assignments: [UUID: [Reference]]
    public let gate: WorkflowNode?
    public let gateValues: [String]
    /// Persisted intermediate values potentially passed through data edges on resume.
    public let priorOutputs: [Excerpt]
    public let expires: Date
    public let recovered: Bool
    public let pendingModels: [ModelProfile]
    public var usesLoopback: Bool { pendingModels.contains { $0.usesNetwork && !$0.isRemote } }
    public var usesRemote: Bool { pendingModels.contains { $0.isRemote } }
}

public struct ControlApproval: Sendable {
    public var read: Bool
    public var write: Bool
    public var tools: Set<ToolGrant>
    public var loopback: Bool
    public var requestRemoteApproval: Bool
    public var confirmedRecovery: Bool
    public var gate: UUID?

    public init(read: Bool = false, write: Bool = false, tools: Set<ToolGrant> = [], loopback: Bool = false,
                requestRemoteApproval: Bool = false, confirmedRecovery: Bool = false, gate: UUID? = nil) {
        self.read = read
        self.write = write
        self.tools = tools
        self.loopback = loopback
        self.requestRemoteApproval = requestRemoteApproval
        self.confirmedRecovery = confirmedRecovery
        self.gate = gate
    }

    func check(_ ticket: ControlTicket) throws {
        guard read && write, tools.isSubset(of: ticket.offeredTools), ticket.requiredTools.isSubset(of: tools),
              !ticket.usesLoopback || loopback, !ticket.usesRemote || requestRemoteApproval,
              !ticket.recovered || confirmedRecovery, ticket.gate?.id == gate
        else { throw ControlFailure.approvalRequired }
    }
}

/// Every HTTP send, including each tool follow-up, passes this exact request
/// through the trusted host. An explicit approval of remote access is also
/// required on the root ticket. Neither is sufficient on its own.
public struct DeliveryPreview: Identifiable, Sendable {
    public var id: UUID { request.id }
    public let runID: UUID
    public let agent: UUID
    public let node: WorkflowNode
    public let request: PreparedModelRequest
    public let inputs: [Reference]
    public let fingerprint: String
    public let expires: Date
}

public typealias DeliveryConfirmation = @Sendable (DeliveryPreview) async throws -> Bool

public struct StreamProgress: Sendable {
    public let runID: UUID
    public let nodeID: UUID
    public let callID: UUID
    public let delta: String
}

struct StepMaterial: Sendable {
    let sources: [Reference]
    let lineage: [Reference]
    let projections: [Excerpt]
    let mapped: [String]
    let parents: [Reference]
    let scope: ScopedSelection

    var bytes: Int { projections.reduce(0) { $0 + $1.text.utf8.count } + mapped.reduce(0) { $0 + $1.utf8.count } }
    var values: [String] { mapped.isEmpty ? projections.map(\.text) : mapped }
    var inputs: [ReviewInput] {
        projections.enumerated().map { ReviewInput(index: $0.offset + 1, kind: $0.element.kind, text: $0.element.text) }
    }
}

/// Immutable graph, Agent definitions, and catalog snapshot shared by parallel jobs.
struct ControlPlan: Sendable {
    let workflow: SavedWorkflow
    let agents: [SavedAgent]
    let graph: WorkflowGraph
    let tools: [ToolDefinition]
    let required: Set<ToolGrant>
    let offered: Set<ToolGrant>
    let library: Library
    let assignments: [UUID: [Reference]]
    let registryID: UUID
    let catalog: Reference?

    var current: [Reference] { [workflow.ref] + agents.map(\.ref) }
    var fixed: [Reference] { workflow.value.nodes.flatMap { assignments[$0.id] ?? [] }.controlUnique() }

    func agent(_ node: WorkflowNode) -> AgentDefinition? { agents.first { $0.id == node.agentID }?.value }

    static func make(store: ControlStore, registry: ToolRegistry, workflow ref: Reference,
                     inputs: [Reference]) async throws -> Self {
        let library = store.library
        guard ref.revision != nil, ref.fragment == nil, validPins(inputs, library: library.id)
        else { throw ControlFailure.invalidScope }
        let workflow = try await store.workflow(ref)
        var agents = [SavedAgent]()
        for link in workflow.links {
            let agent = try await store.agent(link)
            guard agent.value.enabled else { throw ControlFailure.revoked }
            agents.append(agent)
        }
        try ControlStore.validate(workflow.value, agents: agents.map(\.value))
        let graph = try WorkflowGraph(workflow.value)
        var offered = Set<ToolGrant>(), required = Set<ToolGrant>(), assignments = [UUID: [Reference]]()
        for node in graph.order {
            var refs = try node.selected(from: inputs)
            if let agent = agents.first(where: { $0.id == node.agentID })?.value {
                refs = (refs + agent.memory).controlUnique()
                if let allowed = agent.allowed, !Set(refs).isSubset(of: allowed) { throw ControlFailure.invalidScope }
                if node.kind == .tool {
                    required.insert(ToolGrant(agent: agent.id, tool: node.tool))
                } else if node.offerTools {
                    offered.formUnion(agent.tools.map { ToolGrant(agent: agent.id, tool: $0) })
                }
            }
            guard validPins(refs, library: library.id) else { throw ControlFailure.invalidScope }
            assignments[node.id] = refs
        }
        offered.formUnion(required)
        let selected = Set(offered.map(\.tool))
        let snapshot = try await registry.snapshotCatalog()
        let tools = snapshot.tools.filter { selected.contains($0.id) && $0.enabled }
        guard Set(tools.map(\.id)) == selected else { throw ControlFailure.toolDenied }
        let plan = Self(workflow: workflow, agents: agents, graph: graph, tools: tools, required: required,
                        offered: offered, library: library, assignments: assignments,
                        registryID: registry.catalogRef.object, catalog: snapshot.ref)
        guard (1...64).contains(plan.fixed.count) else { throw ControlFailure.invalidScope }
        try await library.checkConstraints(plan.constraints)
        return plan
    }

    static let spaces: [Space] = [.personal, .study, .work]

    var constraints: CommitConstraints {
        // Merge equivalent space ceilings to revalidate each source only once per ceiling.
        var groups = [String: ScopedSelection]()
        for node in graph.order {
            let spaces = agent(node)?.environment.spaces ?? Self.spaces
            let key = spaces.map(\.rawValue).sorted().joined(separator: ".")
            let pins = ((groups[key]?.inputs ?? []) + (assignments[node.id] ?? [])).controlUnique()
            groups[key] = ScopedSelection(pins, spaces: spaces)
        }
        return CommitConstraints(current: current + (tools.isEmpty ? [] : [catalog].compactMap { $0 }),
                                 selections: groups.keys.sorted().compactMap { groups[$0] },
                                 absent: tools.isEmpty || catalog != nil ? [] : [registryID])
    }

    func review(_ saved: SavedRun, expires: Date) async throws -> ControlTicket {
        let run = saved.value
        guard run.workflow == workflow.ref, run.budget == workflow.value.budget,
              run.steps.map(\.id) == workflow.value.nodes.map(\.id),
              zip(run.steps, workflow.value.nodes).allSatisfy({ step, node in
                  step.kind == node.kind && step.parentID == node.parentID && step.name == node.name &&
                  Set(step.lineage).isSubset(of: fixed) && Set(step.feedbackInputs).isSubset(of: fixed)
              }) else { throw ControlFailure.invalidRun }
        try run.spend.check(run.budget)
        let excerpts = try await library.projected(ScopedSelection(fixed, spaces: Self.spaces))
        guard excerpts.reduce(0, { $0 + $1.text.utf8.count }) <= run.budget.maxBytes else {
            throw ControlFailure.budgetExceeded
        }
        let prior = run.steps.flatMap { [$0.output, $0.feedback].compactMap { $0 } }.controlUnique()
        let priorOutputs = try await library.projected(ScopedSelection(prior, spaces: Self.spaces))
        let gate = graph.order.first { $0.id == run.pendingApproval?.id }
        var gateValues = [String]()
        if let gate {
            guard gate.kind == .approval else { throw ControlFailure.invalidRun }
            gateValues = try await material(for: gate, in: run).values
        }
        // Do not request a second grant for a finished predecessor. An
        // unfinished loop can still revisit earlier nodes inside its body.
        var remaining = Set(run.steps.filter { !$0.state.finished }.map(\.id))
        for (loop, body) in graph.bodies where remaining.contains(loop) { remaining.formUnion(body) }
        var must = Set<ToolGrant>(), may = Set<ToolGrant>(), profiles = [ModelProfile]()
        for node in graph.order where remaining.contains(node.id) {
            guard let actor = agent(node) else { continue }
            if node.kind == .tool { must.insert(.init(agent: actor.id, tool: node.tool)) }
            if node.kind == .agent {
                profiles.append(actor.profile)
                if node.offerTools { may.formUnion(actor.tools.map { .init(agent: actor.id, tool: $0) }) }
            }
        }
        return ControlTicket(id: UUID(), run: saved, workflow: workflow, agents: agents, tools: tools,
                             catalogRevision: tools.isEmpty ? nil : catalog,
                             requiredTools: must, offeredTools: may.union(must), excerpts: excerpts,
                             assignments: assignments, gate: gate, gateValues: gateValues, priorOutputs: priorOutputs,
                             expires: expires, recovered: library.isRecovered, pendingModels: profiles)
    }

    func isActive(_ edge: WorkflowEdge, in run: WorkflowRun) -> Bool {
        guard let parent = run.step(edge.from), parent.state == .completed else { return false }
        switch edge.route {
        case .always: return true
        case .whenTrue: return parent.branch == true
        case .whenFalse: return parent.branch == false
        }
    }

    /// Produce a fresh, data-only input. Mapped values carry their entire
    /// lineage; even a count cannot cross an unapproved boundary.
    func material(for node: WorkflowNode, in run: WorkflowRun) async throws -> StepMaterial {
        let worker = agent(node)
        let spaces = worker?.environment.spaces ?? Self.spaces
        let audience = Set(run.inputs + (worker?.memory ?? []))
        var sources = assignments[node.id] ?? []
        let assigned = sources
        var lineage = sources
        var values = [String](), parents = [Reference]()
        if let current = run.step(node.id), let feedback = current.feedback {
            guard let loop = graph.order.first(where: { $0.loopStart == node.id }),
                  Set(current.feedbackInputs).isSubset(of: audience),
                  worker?.allowed.map({ Set(current.feedbackInputs).isSubset(of: $0) }) ?? true
            else { throw ControlFailure.invalidScope }
            let record = try await library.read(feedback)
            guard record.author == "agent.control", record.kind == ControlKind.result,
                  record.content.fields["runID"] == run.id.uuidString,
                  record.content.fields["stepID"] == loop.id.uuidString,
                  record.content.links.allSatisfy({ current.feedbackInputs.contains($0) || run.outputs.contains($0) })
            else { throw ControlFailure.invalidRun }
            values.append(try await library.projected(ScopedSelection([feedback], spaces: spaces))[0].text)
            parents.append(feedback)
            lineage += current.feedbackInputs
        }
        let edges = graph.incoming[node.id] ?? []
        for edge in edges where edge.mapping != .orderOnly && isActive(edge, in: run) {
            guard let prior = run.step(edge.from) else { throw ControlFailure.invalidRun }
            if edge.mapping == .references {
                sources += prior.sources
                lineage += prior.sources
                continue
            }
            lineage += prior.lineage
            guard Set(prior.lineage).isSubset(of: audience),
                  worker?.allowed.map({ Set(prior.lineage).isSubset(of: $0) }) ?? true
            else { throw ControlFailure.invalidScope }
            sources += prior.sources
            if edge.mapping == .count {
                values.append(String(prior.sources.count))
                continue
            }
            guard let output = prior.output else { throw ControlFailure.invalidMapping }
            let text = try await library.projected(ScopedSelection([output], spaces: spaces))[0].text
            let record = try await library.read(output)
            guard record.content.fields["runID"] == run.id.uuidString,
                  record.content.fields["stepID"] == prior.id.uuidString,
                  record.author == "agent.control", record.content.links.allSatisfy({
                      prior.lineage.contains($0) || run.outputs.contains($0)
                  }) else { throw ControlFailure.invalidMapping }
            parents.append(output)
            switch edge.mapping {
            case .output: values.append(text)
            case .findings:
                guard record.kind == "artifact" else { throw ControlFailure.invalidMapping }
                values.append(record.content.fragments.map(\.quote).joined(separator: "\n"))
            default: break
            }
        }
        sources = sources.controlUnique()
        lineage = lineage.controlUnique()
        guard validPins(lineage, library: library.id), Set(lineage).isSubset(of: audience),
              worker?.allowed.map({ Set(lineage).isSubset(of: $0) }) ?? true else { throw ControlFailure.invalidScope }
        let scope = ScopedSelection((lineage + parents).controlUnique(), spaces: spaces)
        let projected = try await library.projected(scope)
        let byRef = Dictionary(uniqueKeysWithValues: projected.map { ($0.ref, $0) })
        let excerpts = try sources.map { ref in
            guard let item = byRef[ref] else { throw ControlFailure.invalidScope }
            return item
        }
        if !values.isEmpty && node.agentID == nil {
            values += assigned.compactMap { byRef[$0]?.text }
        }
        let material = StepMaterial(sources: sources, lineage: lineage, projections: excerpts, mapped: values,
                                    parents: parents.controlUnique(), scope: scope)
        guard material.bytes <= (worker?.environment.maxInputBytes ?? 1_048_576) else {
            throw ControlFailure.budgetExceeded
        }
        return material
    }
}
