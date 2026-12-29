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

    public init(_ kind: Kind, httpStatus: Int? = nil, retryAfterSeconds: Int? = nil) {
        self.kind = kind
        self.httpStatus = httpStatus
        self.retryAfterSeconds = retryAfterSeconds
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
              let name = components.host?.lowercased(), components.query == nil, components.fragment == nil,
              components.user == nil, components.password == nil,
              components.percentEncodedPath == components.path
        else { throw ModelError(.invalidEndpoint) }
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
}

enum RepositoryURL {
    static func validate(_ url: URL) throws {
        let path = url.pathComponents
        let root = "https://api.github.com/repos/"
        guard url.absoluteString.utf8.count <= 512, url.absoluteString.hasPrefix(root),
              url.baseURL == nil, (6...7).contains(path.count),
              path.dropFirst().allSatisfy(ServiceRoot.safeSegment)
        else { throw ModelError(.invalidEndpoint) }
        let route = path.dropFirst(2).joined(separator: "/")
        if path.count == 6, path[4] == "commits", url.absoluteString == root + route { return }
        if path.count == 7, path[4] == "git", path[6].count == 40, path[6].allSatisfy(\.isHexDigit) {
            if path[5] == "trees", url.absoluteString == root + route + "?recursive=1" { return }
            if path[5] == "blobs", url.absoluteString == root + route { return }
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

    init(_ operation: Operation, service: String, loopbackOnly: Bool = false, id: UUID = UUID(),
         payload: Data = Data(), timeout: Int = 60, maxBytes: Int = 2_097_152) {
        self.operation = operation
        self.service = service
        self.loopbackOnly = loopbackOnly
        self.id = id
        self.payload = payload
        self.timeout = timeout
        self.maxBytes = maxBytes
    }

    func check() throws {
        guard (1...600).contains(timeout), (1...8_388_608).contains(maxBytes) else {
            throw ModelError(.invalidInput)
        }
        if operation == .probe {
            guard payload.isEmpty, service.isEmpty else { throw ModelError(.invalidInput) }
            return
        }
        if operation == .repository {
            guard payload.isEmpty, let url = URL(string: service) else { throw ModelError(.invalidEndpoint) }
            try RepositoryURL.validate(url)
            return
        }
        _ = try ServiceRoot(service, loopbackOnly: loopbackOnly)
        switch operation {
        case .chat:
            guard (1...1_048_576).contains(payload.count) else { throw ModelError(.tooLarge) }
        case .saveCredential:
            guard Self.validToken(payload) else { throw ModelError(.credentialUnavailable) }
        default:
            guard payload.isEmpty else { throw ModelError(.invalidInput) }
        }
    }

    static func validToken(_ bytes: Data) -> Bool {
        (1...4_096).contains(bytes.count) && bytes.allSatisfy { (33...126).contains($0) }
    }
}
