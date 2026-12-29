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
    public let activeRequests: Int
    public let remainingCalls: Int
    public let remainingBytes: Int
    public let expires: Date
    public let closed: Bool
}

/// Both the trusted stdio bridge and the index-only model adapter use the same MCP
/// implementation and quota. Never give the raw 'handle' channel to a model.
public actor ToolSession {
    public nonisolated let definitions: [ToolDefinition]
    private let registry: ToolRegistry
    private let scoped: ScopedToolSession
    private var inputs: [Reference]
    private var revoked = false
    private var attempts: Int
    private var pages = [Int: String]()
    private var nextPage = 1

    init(registry: ToolRegistry, library: Library, inputs: [Reference], definitions: [ToolDefinition],
         maxCalls: Int, maxBytes: Int, validFor: TimeInterval) throws {
        self.registry = registry
        self.definitions = definitions
        self.inputs = inputs
        self.attempts = maxCalls
        let builtins = Set(definitions.compactMap { ScopedReadTool(rawValue: $0.id) })
        scoped = try ScopedToolSession(library: library, inputs: inputs, tools: builtins,
                                       extensions: definitions.filter { !$0.isBuiltin },
                                       maxCalls: maxCalls, maxBytes: maxBytes, validFor: validFor)
    }

    public var usage: ToolSessionUsage {
        get async {
            let state = await scoped.usage
            return ToolSessionUsage(activeRequests: state.activeRequests,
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
        guard try await registry.stillEnabled(definitions) else {
            await revoke()
            throw ToolboxError.changed
        }
        guard !revoked, !(await scoped.usage.closed), !revoked else { throw ToolboxError.revoked }
        try Task.checkCancellation()
    }

    private func exchange(_ frame: Data) async throws -> Data? {
        try await check()
        let reply = await scoped.handle(frame)
        try await check()
        return reply
    }

    /// A closed grant suppresses data in flight. Subsequent requests receive the
    /// same closed-session error as the standalone ScopedToolSession.
    public func handle(_ frame: Data) async -> Data? {
        if revoked { return await scoped.handle(frame) }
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
        guard var fields = try? MCPFrame.decode(arguments),
              let schema = try? MCPFrame.decode(tool.inputSchema),
              let allowed = schema["properties"] as? ToolFields, let required = schema["required"] as? [String],
              Set(fields.keys).isSubset(of: allowed.keys), Set(required).isSubset(of: fields.keys),
              ["index", "targetIndex", "limit", "budget", "depth", "page"].allSatisfy({
                  fields[$0] == nil || MCPFrame.integer(fields[$0]) != nil
              }) else { throw ToolboxError.invalidArguments }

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
                case "status", "kind", "text", "textTruncated", "verification", "reversed", "truncated",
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
