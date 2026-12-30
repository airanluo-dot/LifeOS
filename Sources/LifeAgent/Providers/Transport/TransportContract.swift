import Foundation

/// Only finite error codes and bounded status metadata may leave the transport.
public struct ModelError: Error, Sendable, Equatable, Codable {
    public enum Kind: String, Codable, Sendable {
        case invalidProfile, invalidEndpoint, invalidInput, contextExceeded, unavailable, capabilityUnavailable
        case credentialUnavailable, offline, rateLimited, rejected, redirectDenied, tooLarge, invalidResponse
        case timedOut, cancelled, outcomeUnknown
    }

    public let kind: Kind
    public var code: String { kind.rawValue }
    public var outcomeUnknown: Bool { kind == .outcomeUnknown }
    public let httpStatus: Int?
    public let retryAfterSeconds: Int?
    /// A validated provider-reported charge may survive a rejected answer.
    /// This is not a successful generation or proof that no more charge is due.
    public let reportedCostUSD: Double?

    public init(_ kind: Kind, httpStatus: Int? = nil, retryAfterSeconds: Int? = nil,
                reportedCostUSD: Double? = nil) {
        self.kind = kind
        self.httpStatus = httpStatus
        self.retryAfterSeconds = retryAfterSeconds
        self.reportedCostUSD = reportedCostUSD.flatMap { (0...1_000_000).contains($0) ? $0 : nil }
    }
}

/// Build the two permitted model URLs from a strictly parsed base, never from model output.
/// No DNS name (even "localhost") is accepted as a loopback destination.
struct ServiceRoot: Sendable {
    let local: Bool
    let canonical: String

    init(_ input: String, loopbackOnly: Bool) throws {
        guard (1...1_900).contains(input.utf8.count), input.utf8.allSatisfy({ (33...126).contains($0) }),
              !input.contains("%"), !input.contains("\\"), !input.contains("@"),
              let components = URLComponents(string: input), components.string == input,
              let scheme = components.scheme, ["http", "https"].contains(scheme),
              let host = components.host?.lowercased(), components.query == nil, components.fragment == nil,
              components.user == nil, components.password == nil,
              components.percentEncodedPath == components.path
        else { throw ModelError(.invalidEndpoint) }
        let name = host == "::1" ? "[::1]" : host
        local = name == "127.0.0.1" || name == "[::1]"
        guard local || (!loopbackOnly && scheme == "https" && Self.dnsName(name)) else {
            throw ModelError(.invalidEndpoint)
        }
        if let port = components.port, !(1...65_535).contains(port) { throw ModelError(.invalidEndpoint) }
        let authority = scheme + "://" + name + (components.port.map { ":\($0)" } ?? "")
        let path = components.path
        guard (authority + path).lowercased() == input.lowercased(),
              !path.contains("//"), path.split(separator: "/").allSatisfy({ Self.safeSegment(String($0)) })
        else { throw ModelError(.invalidEndpoint) }
        canonical = authority + (path.hasSuffix("/") ? String(path.dropLast()) : path)
    }

    static func safeSegment(_ text: String) -> Bool {
        let valid = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-".utf8
        return !text.isEmpty && text != "." && text != ".." && text.utf8.allSatisfy(valid.contains)
    }

    private static func dnsName(_ name: String) -> Bool {
        guard name.utf8.count <= 253, name != "localhost", !name.hasSuffix(".localhost") else { return false }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy {
            (1...63).contains($0.utf8.count) && !$0.hasPrefix("-") && !$0.hasSuffix("-")
                && !$0.contains("_") && safeSegment(String($0))
        }
    }

    func url(forChat: Bool) throws -> URL {
        guard let value = URL(string: canonical + (forChat ? "/chat/completions" : "/models"))
        else { throw ModelError(.invalidEndpoint) }
        return value
    }

    #if os(Linux)
    /// FoundationNetworking uses libcurl, which can proxy numeric loopback addresses.
    /// Never change process-global proxy settings or trust a DNS-name exception for a literal IP.
    func verifyLoopbackBypass(_ environment: [String: String]) throws {
        guard local else { return }
        let tls = canonical.hasPrefix("https://")
        let proxies = (tls ? ["https_proxy", "HTTPS_PROXY"] : ["http_proxy"]) + ["all_proxy", "ALL_PROXY"]
        guard proxies.contains(where: { environment[$0]?.isEmpty == false }) else { return }
        let host = canonical.hasPrefix((tls ? "https://" : "http://") + "[::1]") ? "::1" : "127.0.0.1"
        let exceptions = environment["no_proxy"] ?? environment["NO_PROXY"] ?? ""
        let addresses = exceptions.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard exceptions == "*" || addresses.contains(host) else { throw ModelError(.invalidEndpoint) }
    }
    #endif
}

enum RepositoryURL {
    static func validate(_ url: URL) throws {
        let root = "https://api.github.com/repos/"
        let raw = url.absoluteString
        guard raw.utf8.count <= 512, raw.hasPrefix(root), url.baseURL == nil
        else { throw ModelError(.invalidEndpoint) }
        let path = String(raw.dropFirst(root.count)).components(separatedBy: "/")
        guard (4...5).contains(path.count), ServiceRoot.safeSegment(path[0]), ServiceRoot.safeSegment(path[1])
        else { throw ModelError(.invalidEndpoint) }
        // A branch is one path parameter. Escaped slashes avoid confusing a multi-part ref
        // with subresources like /commits/{sha}/comments.
        if path.count == 4, path[2] == "commits" {
            let ref = path[3].components(separatedBy: "%2F")
            if ref.count <= 8, ref.allSatisfy(ServiceRoot.safeSegment) { return }
        }
        if path.count == 5, path[2] == "git" {
            let sha = String(path[4].prefix(40))
            guard sha.count == 40, sha.utf8.count == 40, sha.allSatisfy(\.isHexDigit)
            else { throw ModelError(.invalidEndpoint) }
            if path[3] == "trees", path[4] == sha + "?recursive=1" { return }
            if path[3] == "blobs", path[4] == sha { return }
        }
        throw ModelError(.invalidEndpoint)
    }
}

/// The service accepts only these finite operations. It cannot receive arbitrary HTTP verbs,
/// headers, filesystem locations, shell commands or a library handle.
struct TransportRequest: Codable, Sendable {
    enum Operation: String, Codable, Sendable {
        case probe, chat, models, repository, saveCredential, deleteCredential, hasCredential
    }

    let operation: Operation
    let id: UUID
    let service: String
    let loopbackOnly: Bool
    let payload: Data
    let timeout: Int
    let maxBytes: Int
    let credentialScope: UUID?

    init(_ operation: Operation, service: String, loopbackOnly: Bool = false, id: UUID = UUID(),
         payload: Data = Data(), timeout: Int = 60, maxBytes: Int = 2_097_152, credentialScope: UUID? = nil) {
        self.operation = operation
        self.service = service
        self.loopbackOnly = loopbackOnly
        self.id = id
        self.payload = payload
        self.timeout = timeout
        self.maxBytes = maxBytes
        self.credentialScope = credentialScope
    }

    func check() throws {
        guard (1...600).contains(timeout), (1...8_388_608).contains(maxBytes) else {
            throw ModelError(.invalidInput)
        }
        if operation == .probe {
            guard payload.isEmpty, service.isEmpty, credentialScope == nil else { throw ModelError(.invalidInput) }
            return
        }
        if operation == .repository {
            guard payload.isEmpty, credentialScope == nil, let url = URL(string: service)
            else { throw ModelError(.invalidEndpoint) }
            try RepositoryURL.validate(url)
            return
        }
        let root = try ServiceRoot(service, loopbackOnly: loopbackOnly)
        #if os(Linux)
        if operation == .chat || operation == .models {
            try root.verifyLoopbackBypass(ProcessInfo.processInfo.environment)
        }
        #else
        _ = root
        #endif
        switch operation {
        case .chat:
            guard (1...1_048_576).contains(payload.count) else { throw ModelError(.tooLarge) }
        case .saveCredential:
            guard credentialScope != nil, Self.validToken(payload) else { throw ModelError(.credentialUnavailable) }
        case .deleteCredential, .hasCredential:
            guard credentialScope != nil, payload.isEmpty else { throw ModelError(.credentialUnavailable) }
        default:
            guard payload.isEmpty else { throw ModelError(.invalidInput) }
        }
    }

    static func validToken(_ bytes: Data) -> Bool {
        (1...4_096).contains(bytes.count) && bytes.allSatisfy { (33...126).contains($0) }
    }
}
