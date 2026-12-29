import Foundation
import LifeCore

/// Only text crosses the model boundary. References, lengths and the digest are
/// for trusted provenance, accounting and evidence navigation.
public struct ToolResult: Sendable, Equatable {
    public let text: String
    public let references: [Reference]
    public let bytes: Int
    public let status: String
    public let digest: String
}

public struct ToolSessionUsage: Sendable, Equatable {
    public let activeTools: [String]
    public var activeRequests: Int { activeTools.count }
    public let remainingCalls: Int
    public let remainingBytes: Int
    public let expires: Date
    public let closed: Bool
}

/// Both the trusted stdio bridge and the index-only model adapter use the same MCP
/// implementation and quota. Never give the raw 'handle' channel to a model.
public actor ToolSession {
    public nonisolated let definitions: [ToolDefinition]
    nonisolated let catalog: Reference?
    private let registry: ToolRegistry
    private let generation: UUID
    private let scoped: ScopedToolSession
    private var inputs: [Reference]
    private var revoked = false
    private var attempts: Int
    private var pages = [Int: String]()
    private var nextPage = 1

    // Imported relation predicates and status labels can contain arbitrary text.
    // They are metadata, not part of the excerpt shown for model approval.
    private static let predicates: Set<String> = [
        "cites", "supports", "contradicts", "context", "dependsOn", "updates", "supersedes", "mentions",
        "topic", "derivedFrom", "uses", "summarizes", "transcribes", "translationOf", "excerptOf", "generatedFrom"
    ]
    private static let verification: Set<String> = ["unverified", "verified", "confirmed", "disputed", "rejected"]

    init(registry: ToolRegistry, generation: UUID, catalog: Reference?, library: Library, inputs: [Reference],
         definitions: [ToolDefinition], maxCalls: Int, maxBytes: Int, validFor: TimeInterval) throws {
        self.registry = registry
        self.generation = generation
        self.catalog = catalog
        self.definitions = definitions
        self.inputs = inputs
        self.attempts = maxCalls
        let builtins = Set(definitions.compactMap { ScopedReadTool(rawValue: $0.id) })
        let checkpoint = CommitConstraints(current: catalog.map { [$0] } ?? [],
                                           absent: catalog == nil ? [registry.catalogRef.object] : [])
        scoped = try ScopedToolSession(library: library, inputs: inputs, tools: builtins,
                                       extensions: definitions.filter { !$0.isBuiltin },
                                       maxCalls: maxCalls, maxBytes: maxBytes, validFor: validFor,
                                       catalog: checkpoint)
    }

    public var usage: ToolSessionUsage {
        get async {
            let state = await scoped.usage
            return ToolSessionUsage(activeTools: state.activeTools,
                                    remainingCalls: min(attempts, state.remainingCalls),
                                    remainingBytes: state.remainingBytes,
                                    expires: state.expires, closed: revoked || state.closed)
        }
    }

    public func revoke() async {
        revoked = true
        pages.removeAll()
        inputs.removeAll()
        await scoped.revoke()
    }

    private func check() async throws {
        try Task.checkCancellation()
        guard !revoked else { throw ToolboxError.revoked }
        do {
            guard try await registry.stillEnabled(definitions, generation: generation, catalog: catalog)
            else { throw ToolboxError.changed }
        } catch {
            await revoke()
            throw error
        }
        let state = await scoped.usage
        guard !revoked, !state.closed else { throw ToolboxError.revoked }
        try Task.checkCancellation()
    }

    private func exchange(_ frame: Data) async throws -> Data? {
        try await check()
        guard let reply = await scoped.handle(frame) else { return nil }
        try await check()
        return reply
    }

    /// A closed grant suppresses data in flight. Subsequent requests receive the
    /// same closed-session error as the standalone ScopedToolSession.
    public func handle(_ frame: Data) async -> Data? {
        if revoked {
            await scoped.revoke()
            return await scoped.handle(frame)
        }
        do { return try await exchange(frame) }
        catch is CancellationError { return nil }
        catch {
            await revoke()
            return await scoped.handle(frame)
        }
    }

    public func invoke(name: String, arguments: Data) async throws -> ToolResult {
        guard !revoked else { throw ToolboxError.revoked }
        guard attempts > 0 else { throw ToolboxError.quotaExceeded }
        attempts -= 1
        guard let tool = definitions.first(where: { $0.id == name }) else { throw ToolboxError.permissionDenied }
        let (frame, used, page) = try request(tool, arguments: arguments, id: attempts + 1)
        guard let reply = try await exchange(frame) else { throw ToolboxError.revoked }
        return try project(reply, used: used, page: page)
    }

    private func request(_ tool: ToolDefinition, arguments: Data, id: Int) throws -> (Data, Set<Reference>, Int?) {
        var fields = try tool.modelArguments(arguments, inputCount: inputs.count)
        var used = Set<Reference>()
        for (key, wireName) in [("index", "ref"), ("targetIndex", "target")] {
            guard let raw = fields.removeValue(forKey: key) else { continue }
            guard let index = MCPFrame.integer(raw), (1...inputs.count).contains(index)
            else { throw ToolboxError.invalidArguments }
            let reference = inputs[index - 1]
            fields[wireName] = reference.url.absoluteString
            used.insert(reference)
        }
        let page = MCPFrame.integer(fields.removeValue(forKey: "page"))
        if let page {
            guard let token = pages[page] else { throw ToolboxError.invalidArguments }
            fields["cursor"] = token
        }
        let params: ToolFields = [
            "_meta": ["io.modelcontextprotocol/protocolVersion": ScopedToolSession.currentVersion,
                      "io.modelcontextprotocol/clientCapabilities": ToolFields()] as ToolFields,
            "name": tool.id, "arguments": fields
        ]
        let frame = MCPFrame.encode(["jsonrpc": "2.0", "id": id, "method": "tools/call", "params": params])
        guard frame.count <= ScopedToolSession.maximumFrameBytes else { throw ToolboxError.quotaExceeded }
        return (frame, used, page)
    }

    private func project(_ reply: Data, used: Set<Reference>, page: Int?) throws -> ToolResult {
        guard let envelope = try? JSONSerialization.jsonObject(with: reply) as? ToolFields
        else { throw ToolboxError.invalidResponse }
        if let error = envelope["error"] as? ToolFields {
            switch MCPFrame.integer(error["code"]) {
            case -32602: throw ToolboxError.invalidArguments
            case 1001: throw ToolboxError.revoked
            default: throw ToolboxError.invalidResponse
            }
        }
        guard let result = envelope["result"] as? ToolFields, let isError = result["isError"] as? Bool,
              let raw = result["structuredContent"] as? ToolFields, let status = raw["status"] as? String
        else { throw ToolboxError.invalidResponse }
        if isError {
            switch status {
            case "invalidArguments": throw ToolboxError.invalidArguments
            case "unavailable": throw ToolboxError.unavailable
            case "quotaExceeded": throw ToolboxError.quotaExceeded
            case "timeout": throw ToolboxError.timeout
            default: throw ToolboxError.invalidResponse
            }
        }

        var references = used
        func number(_ value: Any) throws -> Int {
            guard let url = value as? String, let position = inputs.firstIndex(where: { $0.url.absoluteString == url })
            else { throw ToolboxError.invalidResponse }
            references.insert(inputs[position])
            return position + 1
        }
        func clean(_ source: ToolFields) throws -> ToolFields {
            var fields = ToolFields()
            for (key, value) in source {
                switch key {
                case "ref": fields["index"] = try number(value)
                case "from": fields["fromIndex"] = try number(value)
                case "to": fields["toIndex"] = try number(value)
                case "roots", "sharedSources", "gaps", "counterevidence":
                    guard let list = value as? [String] else { throw ToolboxError.invalidResponse }
                    fields[key] = try list.map(number)
                case "cycles":
                    guard let list = value as? [[String]] else { throw ToolboxError.invalidResponse }
                    fields[key] = try list.map { try $0.map(number) }
                case "items", "hops", "path":
                    guard let list = value as? [ToolFields] else { throw ToolboxError.invalidResponse }
                    fields[key] = try list.map(clean)
                case "kind" where source["from"] != nil:
                    guard let predicate = value as? String else { throw ToolboxError.invalidResponse }
                    fields[key] = Self.predicates.contains(predicate) ? predicate : "other"
                case "verification":
                    guard let status = value as? String else { throw ToolboxError.invalidResponse }
                    fields[key] = Self.verification.contains(status) ? status : "unverified"
                case "status", "kind", "text", "textTruncated", "reversed", "truncated",
                     "inspected", "visited", "depthBoundary", "facts", "matches", "count":
                    fields[key] = value
                case "nextCursor": break
                default: throw ToolboxError.invalidResponse
                }
            }
            return fields
        }
        var fields = try clean(raw)
        if let page { pages[page] = nil }
        if let token = raw["nextCursor"] as? String {
            fields["nextPage"] = nextPage
            pages[nextPage] = token
            nextPage += 1
        }
        let data = MCPFrame.encode(fields)
        guard data.count <= 131_072 else { throw ToolboxError.quotaExceeded }
        return ToolResult(text: String(decoding: data, as: UTF8.self), references: inputs.filter(references.contains),
                          bytes: data.count, status: status, digest: LifeCore.digest(data))
    }
}
