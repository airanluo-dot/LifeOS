import Foundation
import LifeCore

/// These identifiers are also used by the v1 archive composer. IDs inside a graph
/// are local to that graph. Only Reference carries authority-neutral library identity.
public enum ControlKind {
    public static let agent = "org.lifeos.control.agent"
    public static let workflow = "org.lifeos.control.workflow"
    public static let run = "org.lifeos.control.run"
    public static let schedule = "org.lifeos.control.schedule"
    public static let result = "org.lifeos.control.result"
    public static let imported = "org.lifeos.control.history"
}

public enum ControlFailure: String, Error, Sendable, Codable {
    case invalidDefinition, invalidGraph, invalidLoop, invalidMapping, invalidScope, invalidRun
    case stalePreview, approvalRequired, declined, expired, revoked, busy, budgetExceeded
    case toolDenied, unavailable, blocked, rateLimited, timedOut, persistence, wrongReceipt
    case reconciliationRequired, duplicate, noEffect, unsupportedVersion, invalidExchange
}

func controlTime() -> Int64 { Int64(Date.now.timeIntervalSince1970 * 1_000) }

func controlData(_ value: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
}

extension Array where Element: Hashable {
    func controlUnique() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

func validTitle(_ text: String, limit: Int = 256) -> Bool {
    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= limit &&
    !text.unicodeScalars.contains { CharacterSet.controlCharacters.union(.newlines).contains($0)
        || $0.properties.isBidiControl }
}

func validInstructions(_ text: String, limit: Int = 8_192) -> Bool {
    text.utf8.count <= limit && !text.unicodeScalars.contains {
        ($0.value < 32 && ![9, 10, 13].contains($0.value)) || $0.properties.isBidiControl
    }
}

func validPins(_ pins: [Reference], library: UUID? = nil) -> Bool {
    pins.count <= 64 && Set(pins).count == pins.count &&
    pins.allSatisfy { $0.library == (library ?? pins.first?.library) && $0.revision != nil }
}

/// Environment describes capabilities, never paths, login tokens or command lines.
public struct AgentEnvironment: Codable, Equatable, Sendable {
    public var spaces: [Space]
    public var allowLoopback: Bool
    public var allowRemote: Bool
    public var concurrency: Int
    public var maxInputBytes: Int
    public var maxToolRounds: Int

    public init(spaces: [Space] = [.personal, .study, .work], allowLoopback: Bool = false,
                allowRemote: Bool = false, concurrency: Int = 1,
                maxInputBytes: Int = 131_072, maxToolRounds: Int = 2) {
        self.spaces = spaces
        self.allowLoopback = allowLoopback
        self.allowRemote = allowRemote
        self.concurrency = concurrency
        self.maxInputBytes = maxInputBytes
        self.maxToolRounds = maxToolRounds
    }
}

public struct AgentDefinition: Codable, Equatable, Identifiable, Sendable {
    public var version: Int
    public var id: UUID
    public var name: String
    public var role: String
    public var task: String
    public var profile: ModelProfile
    public var environment: AgentEnvironment
    public var tools: [String]
    /// nil restricts to the run's reviewed scope. An explicit empty list permits no selection.
    public var allowed: [Reference]?
    public var memory: [Reference]
    /// When true, accept only one exact quotation per original source.
    public var verbatimEvidence: Bool?
    /// Omitted in earlier v1 records. A general document never inherits
    /// evidence-report citations or a claim of source verification.
    public var outputFormat: AgentOutputFormat?
    /// When specified, a JSON result must consist of precisely these string fields.
    public var jsonKeys: [String]?
    public var format: AgentOutputFormat { outputFormat ?? .evidence }
    public var hasValidOutputKeys: Bool {
        AgentOutputFormat.validJSONKeys(jsonKeys ?? [], for: format)
    }
    public var enabled: Bool

    public init(id: UUID = UUID(), name: String, role: String, task: String,
                profile: ModelProfile = ModelProfile(), environment: AgentEnvironment = AgentEnvironment(),
                tools: [String] = [], allowed: [Reference]? = nil, memory: [Reference] = [], enabled: Bool = true,
                verbatimEvidence: Bool? = nil, outputFormat: AgentOutputFormat? = nil, jsonKeys: [String]? = nil) {
        version = 1
        self.id = id
        self.name = name
        self.role = role
        self.task = task
        self.profile = profile
        self.environment = environment
        self.tools = tools
        self.allowed = allowed
        self.memory = memory
        self.verbatimEvidence = verbatimEvidence
        self.outputFormat = outputFormat
        self.jsonKeys = jsonKeys
        self.enabled = enabled
    }

    public func copy(named name: String) -> Self {
        var copy = self
        copy.id = UUID()
        copy.name = name
        return copy
    }

    public var pins: [Reference] { (memory + (allowed ?? [])).controlUnique() }

    public func validate(library: UUID? = nil) throws {
        guard version == 1 else { throw ControlFailure.unsupportedVersion }
        let work = environment
        guard hasValidOutputKeys, format == .evidence || (profile.provider != .source && verbatimEvidence != true),
              validTitle(name), validInstructions(role), validInstructions(task),
              !role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              tools.count <= 32, tools.controlUnique() == tools,
              tools.allSatisfy({ validTitle($0, limit: 64) && $0.utf8.allSatisfy {
                  (97...122).contains($0) || (48...57).contains($0) || $0 == 95
              }}),
              !work.spaces.isEmpty, Set(work.spaces).count == work.spaces.count, !work.spaces.contains(.restricted),
              (1...8).contains(work.concurrency), (1...131_072).contains(work.maxInputBytes),
              (0...8).contains(work.maxToolRounds),
              validPins(memory), validPins(allowed ?? []), validPins(pins, library: library),
              allowed.map({ Set(memory).isSubset(of: $0) }) ?? true
        else { throw ControlFailure.invalidDefinition }
        try profile.validate()
        if profile.usesNetwork && !(profile.isRemote ? work.allowRemote : work.allowLoopback) {
            throw ControlFailure.invalidScope
        }
    }
}

public struct ControlBudget: Codable, Equatable, Sendable {
    public var maxBytes: Int
    public var maxTokens: Int
    public var maxToolCalls: Int
    public var maxModelCalls: Int
    /// A nil cap still requires explicit approval of each remote payload.
    public var maxCostUSD: Double?
    public var parallelism: Int
    public var timeoutSeconds: Int

    public init(maxBytes: Int = 2_097_152, maxTokens: Int = 65_536, maxToolCalls: Int = 32,
                maxModelCalls: Int = 16, maxCostUSD: Double? = nil, parallelism: Int = 3,
                timeoutSeconds: Int = 600) {
        self.maxBytes = maxBytes
        self.maxTokens = maxTokens
        self.maxToolCalls = maxToolCalls
        self.maxModelCalls = maxModelCalls
        self.maxCostUSD = maxCostUSD
        self.parallelism = parallelism
        self.timeoutSeconds = timeoutSeconds
    }

    public func validate() throws {
        guard (1...67_108_864).contains(maxBytes), (0...16_777_216).contains(maxTokens),
              (0...512).contains(maxToolCalls), (0...256).contains(maxModelCalls),
              (1...8).contains(parallelism), (1...86_400).contains(timeoutSeconds),
              maxCostUSD.map({ (0...1_000_000).contains($0) }) ?? true else { throw ControlFailure.invalidDefinition }
    }
}

public enum NodeKind: String, CaseIterable, Sendable, Codable {
    case agent, tool, condition, map, loop, approval, organize
}

public enum EdgeRoute: String, CaseIterable, Sendable, Codable {
    case always, whenTrue, whenFalse
}

/// An order-only edge has no data channel. Output text is transferred as
/// untrusted material, never interpolated into instructions.
public enum DataMapping: String, CaseIterable, Sendable, Codable {
    case orderOnly, references, output, findings, count

    /// Fixed-tool nodes take typed JSON arguments, not free-form model text.
    /// A selection can only contain the addresses of original sources.
    public func canDeliver(to kind: NodeKind) -> Bool {
        switch kind {
        case .tool, .organize: self == .orderOnly || self == .references
        default: true
        }
    }
}

public enum ValueTransform: String, CaseIterable, Sendable, Codable {
    case join, firstLine, uniqueLines, count, jsonField
}

public enum ValueTest: String, CaseIterable, Sendable, Codable {
    case nonempty, contains, equals, countAtLeast, always
}

public struct WorkflowEdge: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var from: UUID
    public var to: UUID
    public var route: EdgeRoute
    public var mapping: DataMapping

    public init(id: UUID = UUID(), from: UUID, to: UUID, route: EdgeRoute = .always,
                mapping: DataMapping = .orderOnly) {
        self.id = id
        self.from = from
        self.to = to
        self.route = route
        self.mapping = mapping
    }
}

public struct WorkflowNode: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var kind: NodeKind
    public var agentID: UUID?
    /// A parent must be an upstream node. A child still needs independent input grants.
    public var parentID: UUID?
    public var x: Double
    public var y: Double
    /// nil selects the reviewed list, [] consumes only mapped data and pinned memory.
    /// Positive ordinals are resolved against the frozen selection, never used as identity.
    public var inputIndices: [Int]?
    public var instruction: String
    public var tool: String
    public var arguments: String
    public var offerTools: Bool
    /// If selected, an inactive incoming branch skips the entire step. Older
    /// v1 graphs join when any branch is active. Both modes wait for *all*
    /// dependencies to settle, so a failure never passes as a false condition.
    public var requireAllInputs: Bool?
    public var test: ValueTest
    public var operand: String
    public var transform: ValueTransform
    public var loopStart: UUID?
    public var iterations: Int

    public init(id: UUID = UUID(), name: String, kind: NodeKind = .agent, agentID: UUID? = nil,
                parentID: UUID? = nil, x: Double = 24, y: Double = 24, inputIndices: [Int]? = nil,
                instruction: String = "", tool: String = "", arguments: String = "{}",
                offerTools: Bool = false, test: ValueTest = .nonempty, operand: String = "",
                transform: ValueTransform = .join, loopStart: UUID? = nil, iterations: Int = 2,
                requireAllInputs: Bool? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.agentID = agentID
        self.parentID = parentID
        self.x = x
        self.y = y
        self.inputIndices = inputIndices
        self.instruction = instruction
        self.tool = tool
        self.arguments = arguments
        self.offerTools = offerTools
        self.requireAllInputs = requireAllInputs
        self.test = test
        self.operand = operand
        self.transform = transform
        self.loopStart = loopStart
        self.iterations = iterations
    }

    public func selected(from selection: [Reference]) throws -> [Reference] {
        guard let inputIndices else { return selection }
        return try inputIndices.map {
            guard $0 >= 1, $0 <= selection.count else { throw ControlFailure.invalidScope }
            return selection[$0 - 1]
        }
    }

    func validate() throws {
        let indices = inputIndices ?? []
        guard validTitle(name), (0...100_000).contains(x), (0...100_000).contains(y),
              validInstructions(instruction, limit: 4_096), validInstructions(operand, limit: 512),
              validInstructions(arguments, limit: 16_384), tool.utf8.count <= 64,
              kind == .tool || (arguments == "{}" && tool.isEmpty),
              (kind == .agent || kind == .tool) == (agentID != nil),
              (1...32).contains(iterations), (kind == .loop) == (loopStart != nil),
              (kind == .agent || !offerTools), indices.count <= 64,
              indices.controlUnique() == indices, indices.allSatisfy({ (1...64).contains($0) })
        else { throw ControlFailure.invalidGraph }
        if kind == .tool {
            guard validTitle(tool, limit: 64),
                  (try? MCPFrame.decode(Data(arguments.utf8))) != nil else { throw ControlFailure.invalidDefinition }
        }
        if kind == .condition || kind == .loop {
            if test == .countAtLeast {
                guard let value = Int(operand), (0...65_536).contains(value) else { throw ControlFailure.invalidGraph }
            }
            if test == .contains && operand.isEmpty { throw ControlFailure.invalidGraph }
        }
        if kind == .map && transform == .jsonField && !validTitle(operand, limit: 128) {
            throw ControlFailure.invalidMapping
        }
    }
}

public struct WorkflowDefinition: Codable, Equatable, Identifiable, Sendable {
    public var version: Int
    public var id: UUID
    public var name: String
    public var nodes: [WorkflowNode]
    public var edges: [WorkflowEdge]
    public var budget: ControlBudget

    public init(id: UUID = UUID(), name: String, nodes: [WorkflowNode],
                edges: [WorkflowEdge] = [], budget: ControlBudget = ControlBudget()) {
        version = 1
        self.id = id
        self.name = name
        self.nodes = nodes
        self.edges = edges
        self.budget = budget
    }

    public var agentIDs: [UUID] { nodes.compactMap(\.agentID).controlUnique() }

    public func copy(named name: String) -> Self {
        var next = self
        next.id = UUID()
        next.name = name
        return next
    }

    /// Static check for a step that can never receive an original. Empty
    /// search results and skipped branches are checked again at execution.
    public func lacksSource(for node: WorkflowNode, worker: AgentDefinition?,
                            selectionEmpty: Bool = false) -> Bool {
        guard node.kind == .tool || node.kind == .organize ||
              (node.kind == .agent && (worker?.format == .evidence || node.offerTools)) else { return false }
        let empty = node.inputIndices?.isEmpty ?? selectionEmpty
        return empty && (worker?.memory.isEmpty ?? true) &&
            !edges.contains { $0.to == node.id && $0.mapping == .references }
    }

    public func validate() throws { _ = try WorkflowGraph(self) }
}
