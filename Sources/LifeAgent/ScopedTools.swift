import Foundation
import CoreFoundation
import LifeCore

/// Read-only, in-process MCP surface. The host chooses tools and an exact, ordered grant.
/// Neither protocol negotiation nor any client parameter is an authorization mechanism.
public enum ScopedReadTool: String, Sendable, CaseIterable {
    case locate = "lifeos_locate"
    case read = "lifeos_read"
    case search = "lifeos_search"
    case neighbors = "lifeos_neighbors"
    case explore = "lifeos_explore"
    case evidence = "lifeos_evidence"
}

typealias ToolFields = [String: Any]

private enum RPCIssue: Error {
    case parse, request, params, method, unavailable, arguments, cursor, quota, timeout, closed, version(String)
}

private enum RequestID: Hashable, Sendable {
    case string(String), number(Int)

    init?(_ value: Any?) {
        if let text = value as? String, !text.isEmpty, text.utf8.count <= 128,
           text.rangeOfCharacter(from: .controlCharacters) == nil {
            self = .string(text)
        } else if let n = MCPFrame.integer(value), (-9_007_199_254_740_991...9_007_199_254_740_991).contains(n) {
            self = .number(n)
        } else { return nil }
    }

    var json: Any {
        switch self { case .string(let value): value
        case .number(let value): value }
    }
}

enum MCPFrame {
    static func integer(_ raw: Any?) -> Int? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: n.objCType)) else { return nil }
        return Int(n.stringValue)
    }

    /// Reject duplicate keys (including escaped spellings), excessive depth and trailing
    /// commas before Foundation can choose one interpretation of an ambiguous request.
    static func decode(_ bytes: Data, maxBytes: Int = ScopedToolSession.maximumFrameBytes,
                       maxKeys: Int = 512) throws -> ToolFields {
        guard !bytes.isEmpty, bytes.count <= maxBytes,
              !bytes.contains(0), String(data: bytes, encoding: .utf8) != nil else { throw RPCIssue.parse }
        let b = Array(bytes)
        var frames = [Set<String>](), i = 0, keys = 0, previous: UInt8 = 0
        let space: Set<UInt8> = [9, 10, 13, 32]
        while i < b.count {
            let token = b[i]
            switch token {
            case 123, 91:
                guard frames.count < 16 else { throw RPCIssue.parse }
                frames.append([])
            case 125, 93:
                guard previous != 44, frames.popLast() != nil else { throw RPCIssue.parse }
            case 34:
                let start = i
                i += 1
                while i < b.count, b[i] != 34 { i += b[i] == 92 ? 2 : 1 }
                guard i < b.count else { throw RPCIssue.parse }
                var after = i + 1
                while after < b.count, space.contains(b[after]) { after += 1 }
                if after < b.count, b[after] == 58 {
                    keys += 1
                    guard keys <= maxKeys, i - start <= 512, !frames.isEmpty,
                          let key = try? JSONDecoder().decode(String.self, from: Data(b[start...i])),
                          frames[frames.count - 1].insert(key).inserted else { throw RPCIssue.parse }
                }
            default: break
            }
            if !space.contains(token) { previous = token }
            i += 1
        }
        guard frames.isEmpty, let json = try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed)
        else { throw RPCIssue.parse }
        guard let object = json as? ToolFields else { throw RPCIssue.request }
        return object
    }

    static func encode(_ value: ToolFields) -> Data {
        // All values below are built from finite primitives, strings, arrays and objects.
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Encoding error"}}"#.utf8)
    }
}

private extension Dictionary where Key == String, Value == Any {
    func only(_ allowed: Set<String>) -> Bool { keys.allSatisfy(allowed.contains) }

    func bounded(_ key: String, _ range: ClosedRange<Int>, default fallback: Int) throws -> Int {
        guard let raw = self[key] else { return fallback }
        guard let value = MCPFrame.integer(raw), range.contains(value) else { throw RPCIssue.arguments }
        return value
    }

    func string(_ key: String, maximum: Int = 128, empty: Bool = false) throws -> String {
        guard let raw = self[key] as? String, (empty || !raw.isEmpty),
              raw.utf8.count <= maximum, !raw.contains("\0") else { throw RPCIssue.arguments }
        return raw
    }

    func direction() throws -> GraphQuery.Direction {
        guard self["direction"] != nil else { return .either }
        switch self["direction"] as? String {
        case "incoming": return .incoming
        case "outgoing": return .outgoing
        case "either": return .either
        default: throw RPCIssue.arguments
        }
    }
}

public actor ScopedToolSession {
    public static let legacyVersion = "2025-11-25"
    public static let currentVersion = "2026-07-28"
    public static let maximumFrameBytes = 65_536
    private static let prefix = "io.modelcontextprotocol/"
    private static let server = ["name": "LifeOS", "version": "1.0.0"]
    private static let versions = [currentVersion, legacyVersion]

    private enum Phase { case initial, handshake, legacy, modern, closed }
    private struct Search: Sendable, Equatable {
        let query: String
        let kind: String?
        let limit: Int
    }
    private enum Page: Sendable {
        case search(Search, matches: [Reference], offset: Int)
        case graph(GraphQuery, limit: Int, token: UUID)
        var coreCursor: UUID? {
            if case .graph(_, _, let id) = self { return id }
            return nil
        }
    }
    private enum Command: Sendable {
        case locate(Reference), read(Reference), neighbors(Reference, GraphQuery.Direction)
        case search(Search, matches: [Reference]?, offset: Int)
        case explore(GraphQuery, limit: Int, cursor: UUID?)
        case evidence(Reference, budget: Int)
        case transform(Reference, tool: ToolDefinition, query: String?)
        var coreCursor: UUID? {
            if case .explore(_, _, let cursor) = self { return cursor }
            return nil
        }
    }
    private struct Match: Sendable {
        let ref: Reference
        let kind: String
        let preview: String
        let truncated: Bool
    }
    private struct Neighbor: Sendable {
        let relation: Reference
        let edge: Edge
        let reversed: Bool
    }
    private enum Output: Sendable {
        case located(Excerpt), excerpt(Excerpt), relations([Neighbor])
        case transformed(Reference, ToolboxTransform)
        case search([Match], Page?), graph(GraphPage, Page?), evidence(EvidenceReport)

        var next: Page? {
            switch self {
            case .search(_, let next), .graph(_, let next): return next
            default: return nil
            }
        }
    }

    private let library: Library
    private let tools: Set<ScopedReadTool>
    private let extensions: [ToolDefinition]
    private let catalog: CommitConstraints
    private let deadline: ContinuousClock.Instant
    private let expiry: Date
    private var inputs: [Reference]
    private var phase = Phase.initial
    private var remainingCalls: Int
    private var remainingBytes: Int
    private var requests = 0
    private var used = Set<RequestID>()
    private var pages = [UUID: Page]()
    private var jobs = [RequestID: Task<Output, Error>]()
    private var running = [RequestID: String]()
    private var cancelled = Set<RequestID>()

    public init(library: Library, inputs: [Reference],
                tools: Set<ScopedReadTool> = Set(ScopedReadTool.allCases),
                maxCalls: Int = 64, maxBytes: Int = 1_048_576, validFor: TimeInterval = 600) throws {
        try self.init(library: library, inputs: inputs, tools: tools, extensions: [],
                      maxCalls: maxCalls, maxBytes: maxBytes, validFor: validFor)
    }

    init(library: Library, inputs: [Reference], tools: Set<ScopedReadTool>, extensions: [ToolDefinition],
         maxCalls: Int, maxBytes: Int, validFor: TimeInterval,
         catalog: CommitConstraints = CommitConstraints()) throws {
        guard (1...64).contains(inputs.count), Set(inputs).count == inputs.count,
              inputs.allSatisfy({ $0.library == library.id && $0.revision != nil }),
              (!tools.isEmpty || !extensions.isEmpty), extensions.count <= 32,
              extensions.allSatisfy({ !$0.isBuiltin && $0.enabled && $0.generation != nil }),
              Set(extensions.map(\.id)).count == extensions.count else { throw ReviewError.invalidScope }
        for tool in extensions { try tool.validate() }
        guard (1...512).contains(maxCalls), (1...8_388_608).contains(maxBytes),
              validFor.isFinite, validFor > 0, validFor <= 3_600 else { throw ReviewError.overBudget }
        self.library = library
        self.inputs = inputs
        self.tools = tools
        self.extensions = extensions
        self.catalog = catalog
        remainingCalls = maxCalls
        remainingBytes = maxBytes
        deadline = .now.advanced(by: .seconds(validFor))
        expiry = .now.addingTimeInterval(validFor)
    }

    private var expired: Bool { ContinuousClock.now >= deadline || Date.now >= expiry }

    /// Operational count for the trusted host, never exposed over the protocol.
    public var activeRequestCount: Int { jobs.count }

    var usage: ToolSessionUsage {
        ToolSessionUsage(activeTools: running.values.sorted(), remainingCalls: remainingCalls,
                         remainingBytes: remainingBytes, expires: expiry, closed: expired || phase == .closed)
    }

    public func revoke() async {
        phase = .closed
        for job in jobs.values { job.cancel() }
        let tokens = pages.values.compactMap(\.coreCursor)
        inputs.removeAll()
        used.removeAll()
        pages.removeAll()
        for id in tokens { await library.cancelExploration(id) }
    }

    /// One UTF-8 JSON-RPC frame per call. A notification or cancelled request returns nil.
    /// A host that supports mid-call cancellation must deliver notifications concurrently.
    public func handle(_ frame: Data) async -> Data? {
        let envelope: ToolFields
        do { envelope = try MCPFrame.decode(frame) }
        catch { return failure(error, id: nil) }
        let rawID = envelope["id"]
        let id = RequestID(rawID)
        if rawID == nil, envelope["jsonrpc"] as? String == "2.0", let method = envelope["method"] as? String {
            if phase != .closed, envelope.only(["jsonrpc", "method", "params"]),
               let parameters = (envelope["params"] ?? ToolFields()) as? ToolFields {
                notification(method, parameters)
            }
            return nil
        }
        guard envelope["jsonrpc"] as? String == "2.0",
              let method = envelope["method"] as? String, !method.isEmpty, method.utf8.count <= 128,
              envelope.only(["jsonrpc", "method", "params", "id"]) else {
            return failure(RPCIssue.request, id: id)
        }
        guard let id, jobs[id] == nil, !used.contains(id) else { return failure(RPCIssue.request, id: id) }
        if expired { await revoke() }
        guard phase != .closed else { return failure(RPCIssue.closed, id: id) }
        guard requests < 1_024 else {
            await revoke()
            return failure(RPCIssue.closed, id: id)
        }
        requests += 1
        if phase == .legacy || phase == .handshake || (phase == .initial && method == "initialize") {
            used.insert(id)
        }
        do {
            guard var params = (envelope["params"] ?? ToolFields()) as? ToolFields else { throw RPCIssue.params }
            if method == "initialize" { return try initialize(params, id: id) }
            guard let meta = (params.removeValue(forKey: "_meta") ?? ToolFields()) as? ToolFields else {
                throw RPCIssue.params
            }
            try checkVersion(meta)
            switch method {
            case "server/discover" where phase == .modern:
                guard params.isEmpty else { throw RPCIssue.params }
                return success(["supportedVersions": Self.versions, "capabilities": ["tools": ToolFields()]], id: id, cache: true)
            case "ping" where phase == .legacy:
                guard params.isEmpty else { throw RPCIssue.params }
                return success([:], id: id)
            case "tools/list":
                guard params.isEmpty else { throw RPCIssue.params } // All tools fit on one page.
                let definitions = ScopedReadTool.allCases.filter(tools.contains).map(ToolDefinition.builtin) + extensions
                return success(["tools": definitions.map { $0.rpcDescription() }], id: id, cache: true)
            case "tools/call":
                guard params.only(["name", "arguments"]), let name = params["name"] as? String,
                      let args = (params["arguments"] ?? ToolFields()) as? ToolFields else { throw RPCIssue.params }
                let builtin = ScopedReadTool(rawValue: name)
                let addon = extensions.first { $0.id == name }
                guard builtin.map(tools.contains) == true || addon != nil else { throw RPCIssue.params }
                guard remainingCalls > 0, remainingBytes > 0, jobs.count < 4 else { throw RPCIssue.quota }
                remainingCalls -= 1
                let command: Command
                if let builtin {
                    command = try parse(builtin, args)
                } else if let addon {
                    let requiresQuery = addon.action != .headings
                    guard args.only(requiresQuery ? ["ref", "query"] : ["ref"]),
                          case .read(let ref) = try parse(.read, ["ref": args["ref"] as Any])
                    else { throw RPCIssue.arguments }
                    let query = requiresQuery ? try args.string("query", maximum: 512) : nil
                    command = .transform(ref, tool: addon, query: query)
                } else { throw RPCIssue.params }
                running[id] = name
                defer { running[id] = nil }
                return await run(command, id: id)
            default:
                throw RPCIssue.method
            }
        } catch { return failure(error, id: id) }
    }

    private func notification(_ method: String, _ params: ToolFields) {
        if method == "notifications/initialized", phase == .handshake, params.only(["_meta"]),
           params["_meta"] == nil || params["_meta"] is ToolFields {
            phase = .legacy
        } else if method == "notifications/cancelled", params.only(["requestId", "reason", "_meta"]),
                  params["reason"] == nil || params["reason"] is String,
                  let target = RequestID(params["requestId"]), let job = jobs[target] {
            cancelled.insert(target)
            job.cancel()
        }
    }

    private func initialize(_ params: ToolFields, id: RequestID) throws -> Data {
        guard phase == .initial, params.only(["protocolVersion", "capabilities", "clientInfo", "_meta"]),
              let version = params["protocolVersion"] as? String,
              version.utf8.count == 10,
              version.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil,
              validCapabilities(params["capabilities"]), validClient(params["clientInfo"]),
              params["_meta"] == nil || params["_meta"] is ToolFields else { throw RPCIssue.params }
        // The legacy lifecycle requires offering a supported alternative for older revisions.
        phase = .handshake
        return success([
            "protocolVersion": Self.legacyVersion,
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": Self.server
        ], id: id)
    }

    private func validClient(_ raw: Any?) -> Bool {
        guard let info = raw as? ToolFields, let name = info["name"] as? String, !name.isEmpty,
              name.utf8.count <= 128, let version = info["version"] as? String,
              !version.isEmpty, version.utf8.count <= 128,
              info.only(["name", "version", "title", "description", "icons", "websiteUrl"]) else { return false }
        return ["title", "description", "websiteUrl"].allSatisfy { info[$0] == nil || info[$0] is String }
            && (info["icons"] == nil || info["icons"] is [ToolFields])
    }

    private func validCapabilities(_ raw: Any?) -> Bool {
        guard let capabilities = raw as? ToolFields else { return false }
        return capabilities.values.allSatisfy { $0 is ToolFields }
    }

    private func checkVersion(_ meta: ToolFields) throws {
        let prefix = Self.prefix
        if phase == .legacy {
            guard meta[prefix + "protocolVersion"] == nil, meta[prefix + "clientCapabilities"] == nil
            else { throw RPCIssue.params }
            return
        }
        guard phase == .initial || phase == .modern,
              let version = meta[prefix + "protocolVersion"] as? String, version.utf8.count <= 32 else {
            throw RPCIssue.params
        }
        guard version == Self.currentVersion else { throw RPCIssue.version(version) }
        guard validCapabilities(meta[prefix + "clientCapabilities"]),
              meta[prefix + "clientInfo"] == nil || validClient(meta[prefix + "clientInfo"]) else {
            throw RPCIssue.params
        }
        phase = .modern
    }

    private func parse(_ tool: ScopedReadTool, _ args: ToolFields) throws -> Command {
        func ref(_ key: String = "ref") throws -> Reference {
            let raw = try args.string(key, maximum: 512)
            guard let url = URL(string: raw), let ref = try? Reference(url: url), ref.revision != nil else {
                throw RPCIssue.arguments
            }
            guard inputs.contains(ref) else { throw RPCIssue.unavailable }
            return ref
        }
        func cursor() throws -> UUID? {
            guard args["cursor"] != nil else { return nil }
            guard let key = args["cursor"] as? String, let id = UUID(uuidString: key), pages[id] != nil else {
                throw RPCIssue.cursor
            }
            return id
        }
        switch tool {
        case .locate, .read:
            guard args.only(["ref"]) else { throw RPCIssue.arguments }
            return tool == .locate ? .locate(try ref()) : .read(try ref())
        case .neighbors:
            guard args.only(["ref", "direction"]) else { throw RPCIssue.arguments }
            return .neighbors(try ref(), try args.direction())
        case .evidence:
            guard args.only(["ref", "budget"]) else { throw RPCIssue.arguments }
            return .evidence(try ref(), budget: try args.bounded("budget", 1...128, default: 64))
        case .search:
            guard args.only(["query", "kind", "limit", "cursor"]) else { throw RPCIssue.arguments }
            let query = try args.string("query", maximum: 512, empty: true)
            let kind = args["kind"] == nil ? nil : try args.string("kind", maximum: 160)
            let search = Search(query: query, kind: kind, limit: try args.bounded("limit", 1...16, default: 8))
            if let id = try cursor() {
                guard case let .search(prior, matches, after) = pages[id], prior == search else { throw RPCIssue.cursor }
                pages[id] = nil
                return .search(search, matches: matches, offset: after)
            }
            return .search(search, matches: nil, offset: 0)
        case .explore:
            guard args.only(["ref", "target", "direction", "kinds", "depth", "limit", "cursor"]),
                  let kinds = (args["kinds"] ?? [String]()) as? [String], kinds.count <= 8,
                  kinds.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 160 }), Set(kinds).count == kinds.count
            else { throw RPCIssue.arguments }
            let query = GraphQuery(
                start: try ref(), target: args["target"] == nil ? nil : try ref("target"),
                direction: try args.direction(), kinds: Set(kinds),
                maxDepth: try args.bounded("depth", 1...8, default: 3), maxNodes: 65, edgeBudget: 128)
            let limit = try args.bounded("limit", 1...16, default: 8)
            if let id = try cursor() {
                guard case let .graph(prior, size, token) = pages[id], query == prior, size == limit else {
                    throw RPCIssue.cursor
                }
                pages[id] = nil
                return .explore(query, limit: limit, cursor: token)
            }
            return .explore(query, limit: limit, cursor: nil)
        }
    }

    private func run(_ command: Command, id: RequestID) async -> Data? {
        let library = library, inputs = inputs, catalog = catalog
        let job = Task { try await Self.execute(command, in: library, inputs: inputs, catalog: catalog) }
        jobs[id] = job
        let until = min(deadline, .now.advanced(by: .seconds(3)))
        let timer = Task {
            do {
                try await ContinuousClock().sleep(until: until)
                job.cancel()
            } catch { /* The request ended first. */ }
        }
        let outcome = await withTaskCancellationHandler {
            await job.result
        } onCancel: {
            job.cancel()
        }
        timer.cancel()
        jobs[id] = nil
        let withdrawn = cancelled.remove(id) != nil || Task.isCancelled || phase == .closed
        let proposed: UUID?
        if case .success(let output) = outcome { proposed = output.next?.coreCursor } else { proposed = nil }
        do {
            guard !withdrawn, !expired else { throw RPCIssue.closed }
            guard !job.isCancelled, ContinuousClock.now < until else { throw RPCIssue.timeout }
            let output = try outcome.get()
            let key = output.next.map { _ in UUID() }
            guard key == nil || pages.count < 8 else { throw RPCIssue.quota }
            var body = try payload(output)
            if let key { body["nextCursor"] = key.uuidString }
            let response = toolResponse(body, id: id, isError: false)
            guard response.count <= min(remainingBytes, 131_072) else { throw RPCIssue.quota }
            guard !expired, !Task.isCancelled else { throw RPCIssue.closed }
            if let key { pages[key] = output.next }
            remainingBytes -= response.count
            return response
        } catch {
            // Drop both the consumed cursor and any unpublished replacement, including on revocation.
            if let cursor = command.coreCursor { await library.cancelExploration(cursor) }
            if let proposed { await library.cancelExploration(proposed) }
            if expired { await revoke() }
            if withdrawn || Task.isCancelled { return nil }
            return failure(error, id: id)
        }
    }

    private static func execute(_ command: Command, in library: Library, inputs: [Reference],
                                catalog: CommitConstraints) async throws -> Output {
        let access = Access.selection(inputs)
        let output: Output
        var verify = Set<Reference>()
        func include(_ hop: GraphHop) {
            verify.formUnion([hop.relation, hop.from, hop.to])
        }
        try Task.checkCancellation()
        switch command {
        case .locate(let reference):
            verify.insert(reference)
            output = .located(try await library.excerpt(reference, as: access))
        case .read(let reference):
            verify.insert(reference)
            let item = try await library.excerpt(reference, as: access)
            guard item.text.utf8.count <= 32_768 else { throw RPCIssue.quota }
            output = .excerpt(item)
        case let .transform(reference, tool, query):
            verify.insert(reference)
            let item = try await library.excerpt(reference, as: access)
            guard item.text.utf8.count <= 32_768 else { throw RPCIssue.quota }
            output = .transformed(reference, try ToolboxTransform.run(tool, on: item.text, query: query))
        case let .neighbors(reference, direction):
            let relations = try await library.neighbors(reference, as: access)
            func matches(_ endpoint: Reference) -> Bool {
                endpoint.object == reference.object && endpoint.revision == reference.revision
                    && (reference.fragment == nil || endpoint.fragment == reference.fragment)
            }
            let hops: [Neighbor] = relations.compactMap { relation in
                let from = matches(relation.edge.from), to = matches(relation.edge.to)
                guard (direction != .outgoing && to) || (direction != .incoming && from) else { return nil }
                return Neighbor(relation: relation.ref, edge: relation.edge, reversed: direction == .incoming || !from)
            }
            for hop in hops { verify.formUnion([hop.relation, hop.edge.from, hop.edge.to]) }
            verify.insert(reference)
            output = .relations(hops)
        case let .search(search, prior, offset):
            // Intersect the immutable grant with each item in turn. This uses the same
            // LifeCore search semantics without retaining 64 potentially large full texts.
            var hits = [Match]()
            for ref in inputs {
                try Task.checkCancellation()
                guard let hit = try await library.search(search.query, as: .selection([ref]),
                                                         kind: search.kind, limit: 1).first else { continue }
                let text = String(hit.text.unicodeScalars.prefix(256))
                hits.append(Match(ref: hit.ref, kind: hit.kind, preview: text,
                                  truncated: hit.text.utf8.count > text.utf8.count))
            }
            let ids = hits.map(\.ref)
            guard prior == nil || prior == ids, offset <= hits.count else { throw RPCIssue.cursor }
            let end = min(offset + search.limit, hits.count)
            let next = end < hits.count ? Page.search(search, matches: ids, offset: end) : nil
            verify.formUnion(ids)
            output = .search(Array(hits[offset..<end]), next)
        case let .explore(query, limit, cursor):
            let result = try await library.explore(
                query, as: access, cursor: cursor, limit: limit, milliseconds: 250)
            let next = result.cursor.map { Page.graph(query, limit: limit, token: $0) }
            verify.insert(query.start)
            if let target = query.target { verify.insert(target) }
            for hop in result.hops { include(hop) }
            for hop in result.path ?? [] { include(hop) }
            output = .graph(result, next)
        case let .evidence(reference, budget):
            let report = try await library.evidence(for: reference, as: access, budget: budget)
            verify.insert(reference)
            verify.formUnion(report.roots)
            verify.formUnion(report.repeatedRoots)
            verify.formUnion(report.gaps)
            verify.formUnion(report.counterevidence)
            for cycle in report.cycles { verify.formUnion(cycle) }
            output = .evidence(report)
        }
        do {
            // A search or graph response can span several reads. Check all
            // participating pins and the reviewed catalog in one read snapshot
            // before publishing. Unrelated hidden entries stay indistinguishable
            // from missing entries and cannot prevent a valid single-item read.
            try Task.checkCancellation()
            let included = inputs.filter(verify.contains)
            guard included.count == verify.count else { throw RPCIssue.unavailable }
            let scope = ScopedSelection(included, spaces: [.study, .work, .personal])
            do {
                try await library.checkConstraints(CommitConstraints(
                    current: catalog.current, selections: catalog.selections + [scope], absent: catalog.absent))
            } catch LibraryError.conflict { throw RPCIssue.closed }
            try Task.checkCancellation()
            return output
        } catch {
            if let cursor = output.next?.coreCursor { await library.cancelExploration(cursor) }
            throw error
        }
    }

    private func payload(_ output: Output) throws -> ToolFields {
        func edge(_ item: Neighbor) throws -> ToolFields {
            guard item.edge.kind.utf8.count <= 160, item.edge.status.utf8.count <= 160 else { throw RPCIssue.quota }
            return [
                "ref": item.relation.url.absoluteString, "from": item.edge.from.url.absoluteString,
                "to": item.edge.to.url.absoluteString, "kind": item.edge.kind,
                "verification": item.edge.status, "reversed": item.reversed
            ]
        }
        func hop(_ item: GraphHop) throws -> ToolFields {
            try edge(Neighbor(relation: item.relation, edge: item.edge, reversed: item.reversed))
        }
        func links(_ refs: [Reference]) -> [String] { refs.map { $0.url.absoluteString } }
        switch output {
        case .located(let result):
            return ["status": "exact", "ref": result.ref.url.absoluteString, "kind": result.kind]
        case .excerpt(let result):
            return ["status": "exact", "ref": result.ref.url.absoluteString, "kind": result.kind, "text": result.text]
        case .transformed(let ref, let result):
            var fields: ToolFields = ["status": "exact", "ref": ref.url.absoluteString]
            switch result {
            case let .lines(values, truncated):
                fields["matches"] = values
                fields["truncated"] = truncated
            case let .count(total): fields["count"] = total
            }
            return fields
        case .relations(let hops):
            return ["status": "exhausted", "items": try hops.map(edge)]
        case let .search(matches, next):
            let items: [ToolFields] = matches.map { hit in
                var item: ToolFields = ["ref": hit.ref.url.absoluteString, "kind": hit.kind]
                if tools.contains(.read) {
                    item["text"] = hit.preview
                    item["textTruncated"] = hit.truncated
                }
                return item
            }
            return ["status": next == nil ? "exhausted" : "page", "items": items]
        case .graph(let graph, _):
            let status: String = switch graph.status {
            case .exhausted: "exhausted"
            case .page: "page"
            case .deadline: "deadline"
            case .nodeLimit: "nodeLimit"
            case .edgeLimit: "edgeLimit"
            case .found: "found"
            }
            var result: ToolFields = [
                "status": status, "hops": try graph.hops.map(hop),
                "inspected": graph.inspected, "visited": graph.visited, "depthBoundary": graph.depthBoundary
            ]
            if let path = graph.path { result["path"] = try path.map(hop) }
            return result
        case .evidence(let report):
            return [
                "status": report.truncated ? "budget" : "exhausted", "truncated": report.truncated,
                "roots": links(report.roots), "sharedSources": links(report.repeatedRoots),
                "cycles": report.cycles.map(links), "gaps": links(report.gaps),
                "counterevidence": links(report.counterevidence), "facts": "unverified"
            ]
        }
    }

    private func success(_ body: ToolFields, id: RequestID, cache: Bool = false) -> Data {
        var result = body
        if phase == .modern {
            result["resultType"] = "complete"
            result["_meta"] = [Self.prefix + "serverInfo": Self.server]
            if cache {
                result["ttlMs"] = 0
                result["cacheScope"] = "private"
            }
        }
        return MCPFrame.encode(["jsonrpc": "2.0", "id": id.json, "result": result])
    }

    private func toolResponse(_ body: ToolFields, id: RequestID, isError: Bool) -> Data {
        success(["structuredContent": body, "isError": isError,
                 "content": [["type": "text", "text": String(decoding: MCPFrame.encode(body), as: UTF8.self)]]], id: id)
    }

    private func failure(_ error: Error, id: RequestID?) -> Data {
        func rpc(_ code: Int, _ message: String, data: ToolFields? = nil) -> Data {
            var detail: ToolFields = ["code": code, "message": message]
            if let data { detail["data"] = data }
            return MCPFrame.encode(["jsonrpc": "2.0", "id": id?.json ?? NSNull(), "error": detail])
        }
        func tool(_ code: String) -> Data {
            guard let id else { return rpc(-32600, "Invalid request") }
            return toolResponse(["status": code], id: id, isError: true)
        }
        switch error {
        case RPCIssue.parse: return rpc(-32700, "Parse error")
        case RPCIssue.request: return rpc(-32600, "Invalid request")
        case RPCIssue.method: return rpc(-32601, "Method not found")
        case RPCIssue.params, RPCIssue.cursor, LibraryError.staleCursor: return rpc(-32602, "Invalid params")
        case RPCIssue.version(let value):
            return rpc(-32022, "Unsupported protocol version", data: ["supported": Self.versions, "requested": value])
        case RPCIssue.closed: return rpc(1001, "Session closed")
        case RPCIssue.arguments: return tool("invalidArguments")
        case RPCIssue.quota: return tool("quotaExceeded")
        case RPCIssue.timeout, is CancellationError: return tool("timeout")
        case RPCIssue.unavailable, LibraryError.unavailable, LibraryError.deleted, LibraryError.invalidAnchor,
             LibraryError.invalidReference, LibraryError.wrongLibrary:
            return tool("unavailable")
        default: return rpc(-32603, "Internal error")
        }
    }
}
