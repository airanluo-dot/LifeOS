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
    let host: Bool

    var sourceBytes: Int { projections.reduce(0) { $0 + $1.text.utf8.count } }
    var bytes: Int {
        // Host transforms consume one ordered list. When mixed, mapped already
        // contains the selected originals. Extra projections may exist solely
        // for provenance. Agents have separate original and mapped channels.
        let originals = host && !mapped.isEmpty ? 0 : sourceBytes
        return originals + mapped.reduce(0) { $0 + $1.utf8.count }
    }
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
    let pendingModels: [ModelProfile]
    let library: Library
    let assignments: [UUID: [Reference]]
    let registryID: UUID
    let catalog: Reference?

    var current: [Reference] { [workflow.ref] + agents.map(\.ref) }
    var fixed: [Reference] { workflow.value.nodes.flatMap { assignments[$0.id] ?? [] }.controlUnique() }

    func agent(_ node: WorkflowNode) -> AgentDefinition? { agents.first { $0.id == node.agentID }?.value }

    /// Finished steps cannot run again unless their loop can start another pass.
    /// In particular the final pass can stop at a gate after the last tool call.
    private static func remainingNodes(in graph: WorkflowGraph, resuming run: WorkflowRun?) -> Set<UUID> {
        guard let run, run.attempt > 0 else { return Set(graph.order.map(\.id)) }
        var remaining = Set(run.steps.filter { !$0.state.finished }.map(\.id))
        for node in graph.order where node.kind == .loop && remaining.contains(node.id) {
            if let step = run.step(node.id), step.iteration < node.iterations, let body = graph.bodies[node.id] {
                remaining.formUnion(body)
            }
        }
        return remaining
    }

    static func make(store: ControlStore, registry: ToolRegistry, workflow ref: Reference,
                     inputs: [Reference], resuming run: WorkflowRun? = nil) async throws -> Self {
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
        let remaining = remainingNodes(in: graph, resuming: run)
        var declared = Set<String>(), profiles = [ModelProfile]()
        var offered = Set<ToolGrant>(), required = Set<ToolGrant>(), assignments = [UUID: [Reference]]()
        for node in graph.order {
            var refs = try node.selected(from: inputs)
            let worker = agents.first(where: { $0.id == node.agentID })?.value
            guard !workflow.value.lacksSource(for: node, worker: worker, selectionEmpty: inputs.isEmpty)
            else { throw ControlFailure.invalidScope }
            if let agent = worker {
                refs = (refs + agent.memory).controlUnique()
                if let allowed = agent.allowed, !Set(refs).isSubset(of: allowed) { throw ControlFailure.invalidScope }
                if node.kind == .tool {
                    declared.insert(node.tool)
                    if remaining.contains(node.id) { required.insert(ToolGrant(agent: agent.id, tool: node.tool)) }
                } else if node.kind == .agent {
                    if remaining.contains(node.id) { profiles.append(agent.profile) }
                    if node.offerTools {
                        declared.formUnion(agent.tools)
                        if remaining.contains(node.id) {
                            offered.formUnion(agent.tools.map { ToolGrant(agent: agent.id, tool: $0) })
                        }
                    }
                }
            }
            guard validPins(refs, library: library.id) else { throw ControlFailure.invalidScope }
            assignments[node.id] = refs
        }
        offered.formUnion(required)
        let selected = Set(offered.map(\.tool))
        guard declared.count <= 128 else { throw ControlFailure.invalidDefinition }
        // No live dependency on tools whose work is already checkpointed.
        let snapshot: ToolCatalogSnapshot? = if selected.isEmpty { nil } else { try await registry.snapshotCatalog() }
        let tools = (snapshot?.tools ?? []).filter { selected.contains($0.id) && $0.enabled }
        guard Set(tools.map(\.id)) == selected else { throw ControlFailure.toolDenied }
        if let run, run.attempt > 0 {
            try run.checkToolBindings(against: tools, declared: declared)
        }
        for node in graph.order where node.kind == .tool && remaining.contains(node.id) {
            guard let tool = tools.first(where: { $0.id == node.tool }) else { throw ControlFailure.toolDenied }
            try tool.validateArguments(Data(node.arguments.utf8))
        }
        let plan = Self(workflow: workflow, agents: agents, graph: graph, tools: tools, required: required,
                        offered: offered, pendingModels: profiles, library: library, assignments: assignments,
                        registryID: registry.catalogRef.object, catalog: snapshot?.ref)
        let hasDocumentTask = graph.order.contains { node in
            node.kind == .agent && plan.agent(node).map { $0.format != .evidence } == true
        }
        guard plan.fixed.count <= 64, !plan.fixed.isEmpty || hasDocumentTask else { throw ControlFailure.invalidScope }
        if (run?.attempt ?? 0) == 0 { try plan.checkUnconditionalGates(inputs: inputs) }
        try await library.checkConstraints(plan.constraints)
        return plan
    }

    /// A human gate has the run's reviewed inputs, never an Agent's private
    /// memory. Reject a direct transfer only when the edge and gate must both
    /// activate. A tool may return a narrower set of references. Check those
    /// results and all conditional routes when the gate actually becomes ready.
    private func checkUnconditionalGates(inputs: [Reference]) throws {
        let audience = Set(inputs)
        var unconditional = Set<UUID>()
        for node in graph.order {
            let edges = graph.incoming[node.id] ?? []
            let fixedEdges = edges.filter { $0.route == .always && unconditional.contains($0.from) }
            guard edges.isEmpty || (node.requireAllInputs == true ? fixedEdges.count == edges.count : !fixedEdges.isEmpty)
            else { continue }
            unconditional.insert(node.id)
            guard node.kind == .approval else { continue }
            for edge in fixedEdges where edge.mapping != .orderOnly {
                if edge.mapping == .references, graph.order.first(where: { $0.id == edge.from })?.kind == .tool {
                    continue
                }
                guard Set(assignments[edge.from] ?? []).isSubset(of: audience) else {
                    throw ControlFailure.invalidScope
                }
            }
        }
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
              run.respectsRoutes(in: workflow.value),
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
        return ControlTicket(id: UUID(), run: saved, workflow: workflow, agents: agents, tools: tools,
                             catalogRevision: tools.isEmpty ? nil : catalog,
                             requiredTools: required, offeredTools: offered, excerpts: excerpts,
                             assignments: assignments, gate: gate, gateValues: gateValues, priorOutputs: priorOutputs,
                             expires: expires, recovered: library.isRecovered, pendingModels: pendingModels)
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
        var positions = [(offset: Int, source: Reference)]()
        var displayed = Set<Reference>()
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
        for edge in edges where edge.mapping != .orderOnly && run.isActive(edge) {
            guard let prior = run.step(edge.from) else { throw ControlFailure.invalidRun }
            if edge.mapping == .references {
                sources += prior.sources
                lineage += prior.sources
                if worker == nil {
                    for ref in prior.sources where displayed.insert(ref).inserted {
                        positions.append((offset: values.count, source: ref))
                    }
                }
                continue
            }
            lineage += prior.lineage
            guard Set(prior.lineage).isSubset(of: audience),
                  worker?.allowed.map({ Set(prior.lineage).isSubset(of: $0) }) ?? true
            else { throw ControlFailure.invalidScope }
            if edge.mapping == .count {
                // Preserve the provenance boundary without forwarding source
                // excerpts, even through an intermediate transform.
                values.append(String(prior.sources.count))
                continue
            }
            // Host transforms preserve addressable links for a later
            // collection. A model receives only the selected mapped value.
            // Original wording requires a reference edge or a direct assignment.
            if worker == nil { sources += prior.sources }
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
            // Mix references and mapped strings in the user's edge order.
            // Lineage preserved by output-only edges is never read here.
            var ordered = [String]()
            var cursor = 0
            for position in positions {
                ordered.append(contentsOf: values[cursor..<position.offset])
                guard let item = byRef[position.source] else { throw ControlFailure.invalidMapping }
                ordered.append(item.text)
                cursor = position.offset
            }
            ordered.append(contentsOf: values[cursor...])
            ordered += assigned.filter { displayed.insert($0).inserted }.compactMap { byRef[$0]?.text }
            values = ordered
        }
        let material = StepMaterial(sources: sources, lineage: lineage, projections: excerpts, mapped: values,
                                    parents: parents.controlUnique(), scope: scope, host: worker == nil)
        guard material.bytes <= (worker?.environment.maxInputBytes ?? 1_048_576) else {
            throw ControlFailure.budgetExceeded
        }
        return material
    }
}
