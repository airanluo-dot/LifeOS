import Foundation
import LifeCore

/// The format's v1 is independent of an extension's own version. Keep exact bytes
/// (including whitespace) so re-installation can compare its registered checksum.
public struct ControlTool: Codable, Equatable, Sendable {
    public let version: Int
    public let manifest: String

    public init(_ tool: ToolDefinition) throws {
        version = 1
        manifest = String(decoding: try tool.manifest(), as: UTF8.self)
    }

    public func definition() throws -> ToolDefinition {
        guard version == 1 else { throw ControlFailure.unsupportedVersion }
        return try ToolDefinition.decode(Data(manifest.utf8))
    }
}

extension WorkflowRun {
    /// The first approval binds the full graph. Subsequent approvals can grant
    /// less, but cannot change any definition that could still be invoked.
    /// Registration generations are local to each approval. Compare the exact
    /// manifest bytes so rolling back and explicitly reauthorizing is possible.
    func checkToolBindings(against current: [ToolDefinition], declared: Set<String>? = nil) throws {
        var frozen = [String: ControlTool]()
        for item in toolBindings {
            let id = try item.definition().id
            guard frozen.updateValue(item, forKey: id) == nil else { throw ControlFailure.invalidRun }
        }
        if let declared, Set(frozen.keys) != declared { throw ControlFailure.invalidRun }
        for tool in current {
            guard let item = frozen[tool.id] else { throw ControlFailure.invalidRun }
            guard try item.manifest.utf8.elementsEqual(tool.manifest()) else { throw ToolboxError.versionConflict }
        }
    }
}

/// A read-only snapshot. Foreign library references are kept for provenance;
/// import never creates a live artifact or trusts a foreign receipt as local.
public struct ControlArtifact: Codable, Equatable, Sendable {
    public let version: Int
    public let record: Record

    public init(_ record: Record) throws {
        version = 1
        self.record = record
        try validate()
    }

    func validate(sourceCount: Int? = nil) throws {
        let data = record.content
        guard version == 1, record.schema == 1, record.space != .restricted,
              [ControlKind.result, "artifact", "selection"].contains(record.kind),
              data.fields["control"] == "1", record.author == "agent.control", data.original == nil,
              let step = data.fields["stepID"], UUID(uuidString: step) != nil,
              let run = data.fields["runID"], UUID(uuidString: run) != nil,
              !data.deleted, validTitle(data.title), data.edge == nil, data.links.count <= 512,
              data.links.allSatisfy({ $0.library == record.library && $0.revision != nil }),
              data.fragments.count <= 10_000, Set(data.fragments.map(\.id)).count == data.fragments.count
        else { throw ControlFailure.invalidExchange }
        try BundleConsistency.validate(record, sourceCount: sourceCount)
    }
}

public struct ControlBundle: Codable, Equatable, Sendable {
    public let format: String
    public let version: Int
    public var agents: [AgentDefinition]
    public var workflows: [WorkflowDefinition]
    public var tools: [ControlTool]
    public var runs: [WorkflowRun]
    public var artifacts: [ControlArtifact]

    public init(agents: [AgentDefinition] = [], workflows: [WorkflowDefinition] = [], tools: [ControlTool] = [],
                runs: [WorkflowRun] = [], artifacts: [ControlArtifact] = []) {
        self.format = "org.lifeos.control"
        self.version = 1
        self.agents = agents
        self.workflows = workflows
        self.tools = tools
        self.runs = runs
        self.artifacts = artifacts
    }

    public func validate() throws {
        guard format == "org.lifeos.control", version == 1 else { throw ControlFailure.unsupportedVersion }
        guard agents.count <= 256, workflows.count <= 128, tools.count <= 128, runs.count <= 128,
              artifacts.count <= 4096 else { throw ControlFailure.invalidExchange }
        let definitions = try tools.map { try $0.definition() }
        let ids = agents.map(\.id) + workflows.map(\.id) + runs.map(\.id)
        guard !(ids.isEmpty && tools.isEmpty && artifacts.isEmpty), Set(ids).count == ids.count,
              Set(definitions.map(\.id)).count == tools.count,
              Set(artifacts.map(\.record.ref)).count == artifacts.count else { throw ControlFailure.invalidExchange }
        for agent in agents { try agent.validate() }
        let byID = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) })
        for graph in workflows {
            try ControlStore.validate(graph, agents: graph.agentIDs.compactMap { byID[$0] })
        }
        try BundleConsistency.validate(self, definitions: definitions)
    }

    public func encoded(as format: ExchangeFormat) throws -> Data {
        try validate()
        return try ControlExchange.encode(controlData(self), as: format)
    }

    public static func decode(_ data: Data, as format: ExchangeFormat) throws -> Self {
        let json = try ControlExchange.decode(data, as: format)
        let value = try JSONDecoder().decode(Self.self, from: json)
        try value.validate()
        return value
    }
}

public struct ControlImport: Sendable, Identifiable {
    public let id: UUID
    public let bundle: ControlBundle
    public let format: ExchangeFormat
    public let checksum: String
    fileprivate let data: Data
    fileprivate let library: Library
    fileprivate let destinations: [UUID: Reference]

    public var needsRebinding: [AgentDefinition] {
        bundle.agents.filter { !$0.pins.isEmpty || $0.profile.isRemote }
    }
}

public struct ImportedControl: Codable, Sendable {
    public let archive: Reference
    public let agents: [Reference]
    public let workflows: [Reference]
}

extension ControlStore {
    /// Include only the chosen graph and its exact Agent versions. Source
    /// bodies, approval objects, network headers and registrations stay local.
    public func bundle(for ref: Reference, includeOutputs: Bool = false) async throws -> ControlBundle {
        let record = try await library.read(ref)
        var result = ControlBundle()
        let graph: SavedWorkflow?
        switch record.kind {
        case ControlKind.agent:
            graph = nil
            result.agents = [try decodeAgent(record).value]
        case ControlKind.workflow:
            graph = try decodeWorkflow(record)
        case ControlKind.run:
            let run = try decodeRun(record).value
            result.runs = [run]
            graph = try await workflow(run.workflow)
            if includeOutputs {
                for pin in run.outputs {
                    try Task.checkCancellation()
                    _ = try await library.excerpt(pin, as: .selection([pin]))
                    result.artifacts.append(try await ControlArtifact(library.read(pin)))
                }
            }
        case "artifact", "selection", ControlKind.result:
            _ = try await library.excerpt(record.ref, as: .selection([record.ref]))
            graph = nil
            result.artifacts = [try ControlArtifact(record)]
        case ControlKind.imported:
            guard record.space == .restricted, let key = record.content.fields["exchange"],
                  let type = ExchangeFormat(rawValue: key) else { throw ControlFailure.invalidExchange }
            return try await ControlBundle.decode(library.original(record.ref), as: type)
        default: throw ControlFailure.invalidExchange
        }
        if let graph {
            result.workflows = [graph.value]
            for pin in graph.links { result.agents.append(try await agent(pin).value) }
        }
        let names = Set(result.agents.flatMap(\.tools))
        if let run = result.runs.first, run.attempt > 0 {
            result.tools = run.toolBindings
        } else if !names.isEmpty {
            let registry = ToolRegistry(library: library)
            result.tools = try await registry.catalog().filter { names.contains($0.id) }.map(ControlTool.init)
        }
        try result.validate()
        return result
    }

    public func reviewImport(_ bytes: Data, as format: ExchangeFormat) throws -> ControlImport {
        let bundle = try ControlBundle.decode(bytes, as: format)
        // Reserve fresh identities in the preview, not on each attempt to
        // install it. A repeated confirmation then hits the same command receipt.
        let ids = bundle.agents.map(\.id) + bundle.workflows.map(\.id)
        let destinations = Dictionary(uniqueKeysWithValues: ids.map {
            ($0, Reference(library: library.id, object: UUID(), revision: UUID()))
        })
        return ControlImport(id: UUID(), bundle: bundle, format: format, checksum: digest(bytes),
                             data: bytes, library: library, destinations: destinations)
    }

    /// One atomic import. All executable definitions get new identities. Local
    /// bindings and remote profiles require explicit re-enabling. Catalog mutation
    /// is separate, authenticated by the owner and never implicit on import.
    @discardableResult
    public func install(_ preview: ControlImport) async throws -> ImportedControl {
        guard preview.library === library else { throw ControlFailure.invalidExchange }
        let source = preview.bundle
        try source.validate()
        let names = source.workflows.map(\.name) + source.agents.map(\.name) + source.runs.map(\.name)
        let links = names.isEmpty ? [String(preview.checksum.prefix(12))] : names
        let archive = Content(title: "LifeOS · " + links.first!, text: links.joined(separator: "\n"),
                              fields: ["control": "1", "exchange": preview.format.rawValue,
                                       "trust": "unverified", "checksum": preview.checksum],
                              original: preview.checksum)
        var changes: [Change] = [.create(id: preview.id, kind: ControlKind.imported, space: .restricted, content: archive)]
        var agents = [Reference](), workflows = [Reference]()
        let mapping = preview.destinations
        for var item in source.agents {
            guard let ref = mapping[item.id], let rev = ref.revision else { throw ControlFailure.invalidExchange }
            item.id = ref.object
            if !item.pins.isEmpty {
                item.enabled = false
                item.memory = []
                item.allowed = []
            }
            if item.profile.isRemote { item.enabled = false }
            try item.validate(library: library.id)
            agents.append(ref)
            changes.append(.insert(id: item.id, revision: rev, kind: ControlKind.agent, space: .restricted,
                                   content: try Self.agentContent(item)))
        }
        for var graph in source.workflows {
            let pins = graph.agentIDs.compactMap { mapping[$0] }
            for index in graph.nodes.indices {
                if let id = graph.nodes[index].agentID { graph.nodes[index].agentID = mapping[id]?.object }
            }
            guard let ref = mapping[graph.id], let rev = ref.revision else { throw ControlFailure.invalidExchange }
            graph.id = ref.object
            try graph.validate()
            workflows.append(ref)
            changes.append(.insert(id: graph.id, revision: rev, kind: ControlKind.workflow, space: .restricted,
                                   content: try Self.workflowContent(graph, links: pins)))
        }
        let records = try await library.commit(changes, originals: [preview.data], reason: "control.import",
                                               request: preview.id)
        return ImportedControl(archive: records[0].ref, agents: agents, workflows: workflows)
    }
}
