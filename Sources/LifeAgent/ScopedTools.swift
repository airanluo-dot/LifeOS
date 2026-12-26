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

private typealias Fields = [String: Any]

private enum RPCIssue: Error {
    case parse, request, params, method, unavailable, arguments, cursor, quota, timeout, closed, version(String)
}

private enum RequestID: Hashable, Sendable {
    case string(String), number(Int)

    init?(_ value: Any?) {
        if let text = value as? String, !text.isEmpty, text.utf8.count <= 128,
           text.rangeOfCharacter(from: .controlCharacters) == nil {
            self = .string(text)
        } else if let n = Frame.integer(value), (-9_007_199_254_740_991...9_007_199_254_740_991).contains(n) {
            self = .number(n)
        } else { return nil }
    }

    var json: Any {
        switch self { case .string(let value): value
        case .number(let value): value }
    }
}

private enum Frame {
    static func integer(_ raw: Any?) -> Int? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: n.objCType)) else { return nil }
        return Int(n.stringValue)
    }

    /// Reject duplicate keys (including escaped spellings), excessive depth and trailing
    /// commas before Foundation can choose one interpretation of an ambiguous request.
    static func decode(_ bytes: Data) throws -> Fields {
        guard !bytes.isEmpty, bytes.count <= ScopedToolSession.maximumFrameBytes,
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
                    guard keys <= 512, i - start <= 512, !frames.isEmpty,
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
        guard let object = json as? Fields else { throw RPCIssue.request }
        return object
    }

    static func encode(_ value: Fields) -> Data {
        // All values below are built from finite primitives, strings, arrays and objects.
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Encoding error"}}"#.utf8)
    }
}

private extension Dictionary where Key == String, Value == Any {
    func only(_ allowed: Set<String>) -> Bool { keys.allSatisfy(allowed.contains) }

    func bounded(_ key: String, _ range: ClosedRange<Int>, default fallback: Int) throws -> Int {
        guard let raw = self[key] else { return fallback }
        guard let value = Frame.integer(raw), range.contains(value) else { throw RPCIssue.arguments }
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

private extension ScopedReadTool {
    var definition: Fields {
        let reference: Fields = ["type": "string", "format": "uri", "maxLength": 512,
                                 "description": "A granted, revision-pinned lifeos URL."]
        let direction: Fields = ["type": "string", "enum": ["incoming", "outgoing", "either"]]
        let offset: Fields = ["type": "string", "format": "uuid"]
        let limit: Fields = ["type": "integer", "minimum": 1, "maximum": 16]
        let kind: Fields = ["type": "string", "minLength": 1, "maxLength": 160]
        var required = ["ref"]
        var fields: Fields = ["ref": reference]
        let description: String
        switch self {
        case .locate: description = "Resolve a pinned item or fragment inside the grant. No automatic relocation."
        case .read: description = "Return exactly the authorized text, never an original file or surrounding text."
        case .search:
            description = "Search approved text in grant order. Pass an empty query to list it. Repeat arguments with nextCursor as cursor."
            fields = ["query": ["type": "string", "maxLength": 512], "kind": kind, "limit": limit, "cursor": offset]
            required = ["query"]
        case .neighbors:
            description = "Return explicitly granted relations and their original direction. Both endpoints must be granted."
            fields["direction"] = direction
        case .explore:
            description = "Bounded breadth-first exploration. Repeat arguments with nextCursor as cursor. A target asks for a path."
            fields["direction"] = direction
            fields["target"] = reference
            fields["depth"] = ["type": "integer", "minimum": 1, "maximum": 8]
            fields["limit"] = limit
            fields["cursor"] = offset
            fields["kinds"] = ["type": "array", "items": kind, "maxItems": 8, "uniqueItems": true]
        case .evidence:
            description = "Trace visible sources, counterevidence and gaps. This does not establish factual truth."
            fields["budget"] = ["type": "integer", "minimum": 1, "maximum": 128]
        }
        let schema: Fields = [
            "type": "object", "properties": fields, "required": required, "additionalProperties": false
        ]
        return [
            "name": rawValue, "description": description, "inputSchema": schema,
            "annotations": ["readOnlyHint": true, "destructiveHint": false, "openWorldHint": false]
        ]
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
    private var cancelled = Set<RequestID>()

    public init(library: Library, inputs: [Reference],
                tools: Set<ScopedReadTool> = Set(ScopedReadTool.allCases),
                maxCalls: Int = 64, maxBytes: Int = 1_048_576, validFor: TimeInterval = 600) throws {
        guard (1...64).contains(inputs.count), Set(inputs).count == inputs.count,
              inputs.allSatisfy({ $0.library == library.id && $0.revision != nil }),
              !tools.isEmpty else { throw ReviewError.invalidScope }
        guard (1...512).contains(maxCalls), (1...8_388_608).contains(maxBytes),
              validFor.isFinite, validFor > 0, validFor <= 3_600 else { throw ReviewError.overBudget }
        self.library = library
        self.inputs = inputs
        self.tools = tools
        remainingCalls = maxCalls
        remainingBytes = maxBytes
        deadline = .now.advanced(by: .seconds(validFor))
        expiry = .now.addingTimeInterval(validFor)
    }

    private var expired: Bool { ContinuousClock.now >= deadline || Date.now >= expiry }

    /// Operational count for the trusted host, never exposed over the protocol.
    public var activeRequestCount: Int { jobs.count }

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
        let envelope: Fields
        do { envelope = try Frame.decode(frame) }
        catch { return failure(error, id: nil) }
        let rawID = envelope["id"]
        let id = RequestID(rawID)
        if rawID == nil, envelope["jsonrpc"] as? String == "2.0", let method = envelope["method"] as? String {
            if phase != .closed, envelope.only(["jsonrpc", "method", "params"]),
               let parameters = (envelope["params"] ?? Fields()) as? Fields {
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
            guard var params = (envelope["params"] ?? Fields()) as? Fields else { throw RPCIssue.params }
            if method == "initialize" { return try initialize(params, id: id) }
            guard let meta = (params.removeValue(forKey: "_meta") ?? Fields()) as? Fields else {
                throw RPCIssue.params
            }
            try checkVersion(meta)
            switch method {
            case "server/discover" where phase == .modern:
                guard params.isEmpty else { throw RPCIssue.params }
                return success(["supportedVersions": Self.versions, "capabilities": ["tools": Fields()]], id: id, cache: true)
            case "ping" where phase == .legacy:
                guard params.isEmpty else { throw RPCIssue.params }
                return success([:], id: id)
            case "tools/list":
                guard params.isEmpty else { throw RPCIssue.params } // All tools fit on one page.
                let definitions = ScopedReadTool.allCases.filter(tools.contains).map(\.definition)
                return success(["tools": definitions], id: id, cache: true)
            case "tools/call":
                guard params.only(["name", "arguments"]), let name = params["name"] as? String,
                      let tool = ScopedReadTool(rawValue: name), tools.contains(tool),
                      let args = (params["arguments"] ?? Fields()) as? Fields else { throw RPCIssue.params }
                guard remainingCalls > 0, remainingBytes > 0, jobs.count < 4 else { throw RPCIssue.quota }
                remainingCalls -= 1
                let command = try parse(tool, args)
                return await run(command, id: id)
            default:
                throw RPCIssue.method
            }
        } catch { return failure(error, id: id) }
    }

    private func notification(_ method: String, _ params: Fields) {
        if method == "notifications/initialized", phase == .handshake, params.only(["_meta"]),
           params["_meta"] == nil || params["_meta"] is Fields {
            phase = .legacy
        } else if method == "notifications/cancelled", params.only(["requestId", "reason", "_meta"]),
                  params["reason"] == nil || params["reason"] is String,
                  let target = RequestID(params["requestId"]), let job = jobs[target] {
            cancelled.insert(target)
            job.cancel()
        }
    }

    private func initialize(_ params: Fields, id: RequestID) throws -> Data {
        guard phase == .initial, params.only(["protocolVersion", "capabilities", "clientInfo", "_meta"]),
              let version = params["protocolVersion"] as? String,
              version.utf8.count == 10,
              version.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil,
              validCapabilities(params["capabilities"]), validClient(params["clientInfo"]),
              params["_meta"] == nil || params["_meta"] is Fields else { throw RPCIssue.params }
        // The legacy lifecycle requires offering a supported alternative for older revisions.
        phase = .handshake
        return success([
            "protocolVersion": Self.legacyVersion,
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": Self.server
        ], id: id)
    }

    private func validClient(_ raw: Any?) -> Bool {
        guard let info = raw as? Fields, let name = info["name"] as? String, !name.isEmpty,
              name.utf8.count <= 128, let version = info["version"] as? String,
              !version.isEmpty, version.utf8.count <= 128,
              info.only(["name", "version", "title", "description", "icons", "websiteUrl"]) else { return false }
        return ["title", "description", "websiteUrl"].allSatisfy { info[$0] == nil || info[$0] is String }
            && (info["icons"] == nil || info["icons"] is [Fields])
    }

    private func validCapabilities(_ raw: Any?) -> Bool {
        guard let capabilities = raw as? Fields else { return false }
        return capabilities.values.allSatisfy { $0 is Fields }
    }

    private func checkVersion(_ meta: Fields) throws {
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

    private func parse(_ tool: ScopedReadTool, _ args: Fields) throws -> Command {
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
        let library = library, inputs = inputs
        let job = Task { try await Self.execute(command, in: library, inputs: inputs) }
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

    private static func execute(_ command: Command, in library: Library, inputs: [Reference]) async throws -> Output {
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
            for ref in verify {
                try Task.checkCancellation()
                guard inputs.contains(ref) else { throw RPCIssue.unavailable }
                _ = try await library.excerpt(ref, as: access)
            }
            try Task.checkCancellation()
            return output
        } catch {
            if let cursor = output.next?.coreCursor { await library.cancelExploration(cursor) }
            throw error
        }
    }

    private func payload(_ output: Output) throws -> Fields {
        func edge(_ item: Neighbor) throws -> Fields {
            guard item.edge.kind.utf8.count <= 160, item.edge.status.utf8.count <= 160 else { throw RPCIssue.quota }
            return [
                "ref": item.relation.url.absoluteString, "from": item.edge.from.url.absoluteString,
                "to": item.edge.to.url.absoluteString, "kind": item.edge.kind,
                "verification": item.edge.status, "reversed": item.reversed
            ]
        }
        func hop(_ item: GraphHop) throws -> Fields {
            try edge(Neighbor(relation: item.relation, edge: item.edge, reversed: item.reversed))
        }
        func links(_ refs: [Reference]) -> [String] { refs.map { $0.url.absoluteString } }
        switch output {
        case .located(let result):
            return ["status": "exact", "ref": result.ref.url.absoluteString, "kind": result.kind]
        case .excerpt(let result):
            return ["status": "exact", "ref": result.ref.url.absoluteString, "kind": result.kind, "text": result.text]
        case .relations(let hops):
            return ["status": "exhausted", "items": try hops.map(edge)]
        case let .search(matches, next):
            let items: [Fields] = matches.map { hit in
                var item: Fields = ["ref": hit.ref.url.absoluteString, "kind": hit.kind]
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
            var result: Fields = [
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

    private func success(_ body: Fields, id: RequestID, cache: Bool = false) -> Data {
        var result = body
        if phase == .modern {
            result["resultType"] = "complete"
            result["_meta"] = [Self.prefix + "serverInfo": Self.server]
            if cache {
                result["ttlMs"] = 0
                result["cacheScope"] = "private"
            }
        }
        return Frame.encode(["jsonrpc": "2.0", "id": id.json, "result": result])
    }

    private func toolResponse(_ body: Fields, id: RequestID, isError: Bool) -> Data {
        success(["structuredContent": body, "isError": isError,
                 "content": [["type": "text", "text": String(decoding: Frame.encode(body), as: UTF8.self)]]], id: id)
    }

    private func failure(_ error: Error, id: RequestID?) -> Data {
        func rpc(_ code: Int, _ message: String, data: Fields? = nil) -> Data {
            var detail: Fields = ["code": code, "message": message]
            if let data { detail["data"] = data }
            return Frame.encode(["jsonrpc": "2.0", "id": id?.json ?? NSNull(), "error": detail])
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
