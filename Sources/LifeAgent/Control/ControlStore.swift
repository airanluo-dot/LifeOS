import Foundation
import LifeCore

public struct SavedDefinition<Value: Sendable>: Identifiable, Sendable {
    public var id: UUID { ref.object }
    public let ref: Reference
    public let value: Value
    public let links: [Reference]
    public let recordedMS: Int64

    init(_ record: Record, _ value: Value) {
        self.ref = record.ref
        self.value = value
        self.links = record.content.links
        self.recordedMS = record.recordedMS
    }
}

public typealias SavedAgent = SavedDefinition<AgentDefinition>
public typealias SavedWorkflow = SavedDefinition<WorkflowDefinition>

extension Record {
    func controlValue<T: Decodable>(_ type: T.Type, kind: String) throws -> T {
        guard self.kind == kind, schema == 1, space == .restricted, !content.deleted,
              let payload = content.payload else { throw ControlFailure.unavailable }
        return try JSONDecoder().decode(type, from: payload)
    }
}

/// Commands never infer an edit from a matching title, URL or imported UUID.
/// A baseline is mandatory to update, and copied definitions receive fresh IDs.
public struct ControlStore: Sendable {
    public let library: Library
    public init(library: Library) { self.library = library }

    static func agentContent(_ agent: AgentDefinition) throws -> Content {
        let body = [agent.role, agent.task, agent.profile.provider.rawValue + " · " + agent.profile.model,
                    agent.tools.joined(separator: ", ")].filter { !$0.isEmpty }.joined(separator: "\n")
        return Content(title: agent.name, text: body, links: agent.pins,
                       fields: ["control": "1", "enabled": String(agent.enabled), "outputFormat": agent.format.rawValue],
                       payload: try controlData(agent))
    }

    static func workflowContent(_ workflow: WorkflowDefinition, links: [Reference]) throws -> Content {
        let lines = workflow.nodes.map { $0.name + " · " + $0.kind.rawValue }
        let fragments = zip(workflow.nodes, lines).map { node, line in
            Fragment(id: node.id, quote: line, anchor: .node(id: node.id))
        }
        return Content(title: workflow.name, text: lines.joined(separator: "\n"), fragments: fragments,
                       links: links, fields: ["control": "1"], payload: try controlData(workflow))
    }

    func decodeAgent(_ record: Record) throws -> SavedAgent {
        let value = try record.controlValue(AgentDefinition.self, kind: ControlKind.agent)
        try value.validate(library: library.id)
        guard value.id == record.id, value.pins == record.content.links else { throw ControlFailure.invalidDefinition }
        return SavedDefinition(record, value)
    }

    func decodeWorkflow(_ record: Record) throws -> SavedWorkflow {
        let value = try record.controlValue(WorkflowDefinition.self, kind: ControlKind.workflow)
        try value.validate()
        guard value.id == record.id, value.agentIDs == record.content.links.map(\.object),
              record.content.links.allSatisfy({ $0.fragment == nil && $0.revision != nil && $0.library == library.id })
        else { throw ControlFailure.invalidDefinition }
        return SavedDefinition(record, value)
    }

    public func agent(_ ref: Reference) async throws -> SavedAgent { try await decodeAgent(library.read(ref)) }
    public func workflow(_ ref: Reference) async throws -> SavedWorkflow { try await decodeWorkflow(library.read(ref)) }

    public func agents(limit: Int = 100, offset: Int = 0) async throws -> [SavedAgent] {
        try await library.list(kind: ControlKind.agent, limit: limit, offset: offset).map(decodeAgent)
    }

    public func workflows(limit: Int = 100, offset: Int = 0) async throws -> [SavedWorkflow] {
        try await library.list(kind: ControlKind.workflow, limit: limit, offset: offset).map(decodeWorkflow)
    }

    private func save(id: UUID, kind: String, content: Content, base: Reference?,
                      constraints: CommitConstraints) async throws -> Record {
        let change: Change
        if let base {
            let prior = try await library.read(base)
            guard prior.kind == kind, prior.space == .restricted, prior.schema == 1, prior.id == id,
                  base == prior.ref, prior.content.fields["memory"] == nil, !prior.content.deleted
            else { throw ControlFailure.stalePreview }
            change = .revise(base: base, content: content)
        } else {
            change = .create(id: id, kind: kind, space: .restricted, content: content)
        }
        return try await library.commit([change], reason: base == nil ? "control.create" : "control.edit",
                                        constraints: constraints)[0]
    }

    @discardableResult
    public func save(_ agent: AgentDefinition, replacing base: Reference? = nil) async throws -> SavedAgent {
        try agent.validate(library: library.id)
        let scopes = agent.enabled ? [ScopedSelection(agent.pins, spaces: agent.environment.spaces)] : []
        let record = try await save(id: agent.id, kind: ControlKind.agent, content: Self.agentContent(agent),
                                    base: base, constraints: CommitConstraints(selections: scopes))
        return SavedDefinition(record, agent)
    }

    static func validate(_ workflow: WorkflowDefinition, agents: [AgentDefinition]) throws {
        try workflow.validate()
        guard agents.map(\.id) == workflow.agentIDs else { throw ControlFailure.invalidDefinition }
        for node in workflow.nodes {
            let worker = agents.first { $0.id == node.agentID }
            guard !workflow.lacksSource(for: node, worker: worker) else { throw ControlFailure.invalidScope }
            guard node.agentID != nil else { continue }
            guard let agent = worker else { throw ControlFailure.invalidDefinition }
            if agent.format != .evidence && workflow.edges.contains(where: { $0.from == node.id && $0.mapping == .findings }) {
                throw ControlFailure.invalidMapping
            }
            if node.kind == .agent, let keys = agent.jsonKeys, !keys.isEmpty {
                for edge in workflow.edges where edge.from == node.id && edge.mapping == .output {
                    guard let target = workflow.nodes.first(where: { $0.id == edge.to }),
                          target.kind != .map || target.transform != .jsonField || keys.contains(target.operand)
                    else { throw ControlFailure.invalidMapping }
                }
            }
            if node.kind == .tool && !agent.tools.contains(node.tool) { throw ControlFailure.toolDenied }
            if node.offerTools && (agent.tools.isEmpty || agent.profile.provider == .source ||
                                    agent.environment.maxToolRounds == 0) { throw ControlFailure.toolDenied }
        }
    }

    /// Re-saving a graph explicitly binds the reviewed Agent versions. Edits to
    /// an Agent can invalidate a graph but can never silently switch its model.
    @discardableResult
    public func save(_ workflow: WorkflowDefinition, replacing base: Reference? = nil,
                     using versions: [Reference]? = nil) async throws -> SavedWorkflow {
        try workflow.validate()
        var agents = [SavedAgent]()
        for id in workflow.agentIDs {
            let saved = try await agent(Reference(library: library.id, object: id))
            if let versions, !versions.contains(saved.ref) { throw ControlFailure.stalePreview }
            agents.append(saved)
        }
        try Self.validate(workflow, agents: agents.map(\.value))
        let pins = agents.map(\.ref)
        let content = try Self.workflowContent(workflow, links: pins)
        let record = try await save(id: workflow.id, kind: ControlKind.workflow, content: content, base: base,
                                    constraints: CommitConstraints(current: pins))
        return SavedDefinition(record, workflow)
    }
}
