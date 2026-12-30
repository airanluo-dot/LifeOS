import Foundation
import LifeCore

public enum ToolboxError: String, Error, Sendable {
    case malformedManifest, incompatibleAPI, versionConflict, damagedCatalog, permissionDenied
    case unavailable, invalidArguments, quotaExceeded, timeout, revoked, changed, invalidResponse
}

/// A capability is a ceiling at installation. Calling a tool additionally requires its
/// exact name, a fresh host grant and a pinned scope that still passes LifeCore policy.
public enum ToolCapability: String, Codable, CaseIterable, Sendable {
    case locateSelection, readSelection, searchSelection, traverseSelection, inspectEvidence
}

enum ToolOperation: String, Codable, Sendable {
    case locate, read, search, neighbors, explore, evidence
    case matchingLines, headings, countOccurrences

    var capability: ToolCapability {
        switch self {
        case .locate: .locateSelection
        case .read, .matchingLines, .headings, .countOccurrences: .readSelection
        case .search: .searchSelection
        case .neighbors, .explore: .traverseSelection
        case .evidence: .inspectEvidence
        }
    }

    var title: String {
        switch self {
        case .read: "Read excerpt"
        case .locate: "Locate source"
        case .search: "Search selection"
        case .neighbors: "Inspect relations"
        case .explore: "Explore paths"
        case .evidence: "Check evidence"
        case .matchingLines: "Extract matching lines"
        case .headings: "Extract headings"
        case .countOccurrences: "Count occurrences"
        }
    }

    var isBuiltin: Bool {
        switch self {
        case .matchingLines, .headings, .countOccurrences: false
        default: true
        }
    }

    var summary: String {
        switch self {
        case .read: "Return exactly the authorized text, never an original file or surrounding text."
        case .locate: "Resolve a pinned item or fragment inside the grant. No automatic relocation."
        case .search: "Search approved text in grant order. Pass an empty query to list it."
        case .neighbors: "Return explicitly granted relations in their original direction. Both endpoints must be granted."
        case .explore: "Bounded breadth-first exploration. A target asks for a path."
        case .evidence: "Trace visible sources, counterevidence and gaps. This does not establish factual truth."
        case .matchingLines: "Extract matching lines from the approved text with a literal search."
        case .headings: "Extract Markdown ATX heading lines from the approved text."
        case .countOccurrences: "Count non-overlapping occurrences of a literal query inside approved text."
        }
    }
}

private struct ToolManifest: Codable, Equatable, Sendable {
    let format: String
    let api: Int
    let schema: Int
    let version: Int
    let id: String
    let name: String
    let operation: ToolOperation
    let maxResults: Int?
    let caseSensitive: Bool?
    let capabilities: [ToolCapability]

    static func builtin(_ tool: ScopedReadTool) -> Self {
        let action: ToolOperation = switch tool {
        case .locate: .locate
        case .read: .read
        case .search: .search
        case .neighbors: .neighbors
        case .explore: .explore
        case .evidence: .evidence
        }
        return Self(format: "org.lifeos.tool", api: 1, schema: 1, version: 1, id: tool.rawValue,
                    name: action.title, operation: action, maxResults: nil, caseSensitive: nil,
                    capabilities: [action.capability])
    }

    func validate() throws {
        guard format == "org.lifeos.tool", api == 1, schema == 1 else { throw ToolboxError.incompatibleAPI }
        if operation.isBuiltin {
            guard let tool = ScopedReadTool(rawValue: id), Self.builtin(tool) == self
            else { throw ToolboxError.malformedManifest }
            return
        }
        let letters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_")
        guard (1...1_000_000).contains(version),
              (3...64).contains(id.utf8.count), !id.hasPrefix("lifeos_"),
              id.utf8.first.map({ (97...122).contains($0) }) == true,
              id.unicodeScalars.allSatisfy(letters.contains),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.utf8.count <= 160, !name.contains("://"),
              name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.union(.newlines).contains($0)
                  && $0.properties.generalCategory != .format }),
              capabilities == [operation.capability],
              operation == .countOccurrences ? maxResults == nil : (1...32).contains(maxResults ?? 0),
              operation == .headings ? caseSensitive == nil : caseSensitive != nil
        else { throw ToolboxError.malformedManifest }
    }
}

/// Installation state is intentionally separate from the portable manifest. The
/// host generates descriptions and both schemas. An extension supplies no prompts.
public struct ToolDefinition: Identifiable, Equatable, Sendable, Codable {
    private let spec: ToolManifest
    private let original: Data?
    public let enabled: Bool
    public let generation: UUID?

    public var id: String { spec.id }
    public var name: String { spec.name }
    public var version: Int { spec.version }
    public var schema: Int { spec.schema }
    public var api: Int { spec.api }
    public var capabilities: [ToolCapability] { spec.capabilities }
    public var isBuiltin: Bool { spec.operation.isBuiltin }
    public var operationName: String { spec.operation.rawValue }
    public var maxResults: Int? { spec.maxResults }
    public var caseSensitive: Bool? { spec.caseSensitive }
    var action: ToolOperation { spec.operation }

    public var description: String { summary(indexed: true) }
    public var inputSchema: Data { MCPFrame.encode(input(indexed: true)) }
    public var outputSchema: Data { MCPFrame.encode(output(indexed: true)) }
    public var modelTool: ModelTool { ModelTool(name: id, description: description, inputSchema: inputSchema) }

    private init(_ spec: ToolManifest, original: Data? = nil, enabled: Bool, generation: UUID?) {
        self.original = original
        self.spec = spec
        self.enabled = enabled
        self.generation = generation
    }

    static func builtin(_ name: ScopedReadTool) -> Self { Self(.builtin(name), enabled: true, generation: nil) }

    func registered(enabled: Bool, generation: UUID) -> Self {
        Self(spec, original: original, enabled: enabled, generation: generation)
    }

    /// Reject ambiguous input before JSONDecoder can collapse a duplicate key or parse a
    /// floating-point integer. Installation is a distinct, host-only operation.
    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= 16_384, let fields = try? MCPFrame.decode(data),
              Set(fields.keys).isSubset(of: ["format", "api", "schema", "version", "id", "name",
                                            "operation", "maxResults", "caseSensitive", "capabilities"]),
              ["api", "schema", "version", "maxResults"].allSatisfy({
                  fields[$0] == nil || MCPFrame.integer(fields[$0]) != nil
              }), !(fields["caseSensitive"] is NSNull),
              let spec = try? JSONDecoder().decode(ToolManifest.self, from: data)
        else { throw ToolboxError.malformedManifest }
        try spec.validate()
        return Self(spec, original: spec.operation.isBuiltin ? nil : data, enabled: spec.operation.isBuiltin, generation: nil)
    }

    /// Return the exact original extension bytes. Activation is never exported as a grant.
    public func manifest() throws -> Data {
        try spec.validate()
        if let original {
            guard !isBuiltin, try Self.decode(original).spec == spec else { throw ToolboxError.malformedManifest }
            return original
        }
        guard isBuiltin else { throw ToolboxError.malformedManifest }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(spec)
    }

    public func validate() throws { _ = try manifest() }

    private func summary(indexed: Bool) -> String {
        var result = action.summary
        if let caseSensitive { result += caseSensitive ? " Case sensitive." : " Case insensitive." }
        if let maxResults { result += " At most \(maxResults) results." }
        if indexed { result += " Use one-based source numbers." }
        if action == .explore || action == .search {
            result += indexed ? " Repeat arguments with nextPage as page." : " Repeat arguments with nextCursor as cursor."
        }
        return result
    }

    func rpcDescription() -> ToolFields {
        [
            "name": id, "description": summary(indexed: false),
            "inputSchema": input(indexed: false), "outputSchema": output(indexed: false),
            "annotations": ["readOnlyHint": true, "destructiveHint": false,
                            "openWorldHint": false, "idempotentHint": true]
        ]
    }
}

// The wire interface addresses exact lifeos:// references. The model sees only
// one-based input numbers and session-local page numbers. No RPC envelope crosses over.
extension ToolDefinition {
    private func reference(_ indexed: Bool) -> ToolFields {
        if indexed { return ["type": "integer", "minimum": 1, "maximum": 64] }
        return ["type": "string", "format": "uri", "maxLength": 512]
    }

    private func input(indexed: Bool) -> ToolFields {
        let ref = indexed ? "index" : "ref"
        let kind: ToolFields = ["type": "string", "minLength": 1, "maxLength": 160]
        let query: ToolFields = ["type": "string", "minLength": 1, "maxLength": 512]
        let limit: ToolFields = ["type": "integer", "minimum": 1, "maximum": 16]
        let direction: ToolFields = ["type": "string", "enum": ["incoming", "outgoing", "either"]]
        var required = [ref]
        var fields: ToolFields = [ref: reference(indexed)]
        switch action {
        case .locate, .read, .headings: break
        case .search:
            fields = ["query": ["type": "string", "maxLength": 512], "kind": kind, "limit": limit]
            required = ["query"]
        case .neighbors: fields["direction"] = direction
        case .explore:
            fields["direction"] = direction
            fields[indexed ? "targetIndex" : "target"] = reference(indexed)
            fields["depth"] = ["type": "integer", "minimum": 1, "maximum": 8]
            fields["limit"] = limit
            fields["kinds"] = ["type": "array", "items": kind, "maxItems": 8, "uniqueItems": true]
        case .evidence: fields["budget"] = ["type": "integer", "minimum": 1, "maximum": 128]
        case .matchingLines, .countOccurrences:
            fields["query"] = query
            required.append("query")
        }
        if action == .search || action == .explore {
            if indexed { fields["page"] = ["type": "integer", "minimum": 1, "maximum": 512] }
            else { fields["cursor"] = ["type": "string", "format": "uuid"] }
        }
        return ["type": "object", "properties": fields, "required": required, "additionalProperties": false]
    }

    private func output(indexed: Bool) -> ToolFields {
        let ref = indexed ? "index" : "ref"
        let link = reference(indexed)
        let string: ToolFields = ["type": "string"]
        let flag: ToolFields = ["type": "boolean"]
        let count: ToolFields = ["type": "integer", "minimum": 0]
        func list(_ schema: ToolFields) -> ToolFields { ["type": "array", "items": schema] }
        let relation: ToolFields = [
            ref: link, indexed ? "fromIndex" : "from": link, indexed ? "toIndex" : "to": link,
            "kind": string, "verification": string, "reversed": flag
        ]
        let edge: ToolFields = ["type": "object", "properties": relation,
                                "required": relation.keys.sorted(), "additionalProperties": false]
        let hit: ToolFields = ["type": "object", "properties": [ref: link, "kind": string, "text": string,
                                                                 "textTruncated": flag],
                               "required": [ref, "kind"], "additionalProperties": false]
        var fields: ToolFields = ["status": string]
        switch action {
        case .locate, .read:
            fields[ref] = link
            fields["kind"] = string
            if action == .read { fields["text"] = string }
        case .neighbors: fields["items"] = list(edge)
        case .search: fields["items"] = list(hit)
        case .explore:
            fields["hops"] = list(edge)
            fields["path"] = list(edge)
            fields["inspected"] = count
            fields["visited"] = count
            fields["depthBoundary"] = count
        case .evidence:
            for key in ["roots", "sharedSources", "gaps", "counterevidence"] { fields[key] = list(link) }
            fields["cycles"] = list(list(link))
            fields["facts"] = string
            fields["truncated"] = flag
        case .matchingLines, .headings:
            fields[ref] = link
            fields["matches"] = list(string)
            fields["truncated"] = flag
        case .countOccurrences:
            fields[ref] = link
            fields["count"] = count
        }
        if action == .search || action == .explore {
            if indexed { fields["nextPage"] = count }
            else { fields["nextCursor"] = ["type": "string", "format": "uuid"] }
        }
        return ["type": "object", "properties": fields, "required": ["status"], "additionalProperties": false]
    }
}

extension ToolDefinition {
    /// Used by the editor as an early diagnostic. Invocation still parses and
    /// checks against the session's real scope and MCP validates the wire frame.
    public func validateArguments(_ data: Data, inputCount: Int = 64) throws {
        _ = try modelArguments(data, inputCount: inputCount)
    }

    func modelArguments(_ data: Data, inputCount: Int) throws -> ToolFields {
        let schema = input(indexed: true)
        guard (0...64).contains(inputCount), let fields = try? MCPFrame.decode(data),
              let allowed = schema["properties"] as? ToolFields, let required = schema["required"] as? [String],
              Set(fields.keys).isSubset(of: allowed.keys), Set(required).isSubset(of: fields.keys)
        else { throw ToolboxError.invalidArguments }
        func validKind(_ kind: String) -> Bool { (1...160).contains(kind.utf8.count) && !kind.contains("\0") }
        for (key, value) in fields {
            let valid: Bool
            switch key {
            case "query":
                valid = (value as? String).map {
                    (action == .search || !$0.isEmpty) && $0.utf8.count <= 512 && !$0.contains("\0")
                } ?? false
            case "kind": valid = (value as? String).map(validKind) ?? false
            case "kinds":
                valid = (value as? [String]).map {
                    $0.count <= 8 && Set($0).count == $0.count && $0.allSatisfy(validKind)
                } ?? false
            case "direction":
                valid = ["outgoing", "incoming", "either"].contains(value as? String ?? "")
            case "index", "targetIndex":
                valid = MCPFrame.integer(value).map { $0 > 0 && $0 <= inputCount } ?? false
            case "limit": valid = (1...16).contains(MCPFrame.integer(value) ?? 0)
            case "budget": valid = (1...128).contains(MCPFrame.integer(value) ?? 0)
            case "depth": valid = (1...8).contains(MCPFrame.integer(value) ?? 0)
            case "page": valid = (1...512).contains(MCPFrame.integer(value) ?? 0)
            default: valid = false
            }
            guard valid else { throw ToolboxError.invalidArguments }
        }
        return fields
    }
}
