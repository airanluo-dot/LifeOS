import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import CSQLite
#endif

public enum LibraryError: String, Error, Sendable {
    case invalidReference, unsupportedVersion, wrongLibrary, unavailable, deleted, offline, malformed
    case conflict, repeatedRequest, corrupt, unsupportedSchema, destinationExists, tooLarge, invalidCommand
    case invalidAnchor, invalidLink, invalidRange, staleCursor, ambiguous, locked, cancelled
}

public func digest(_ data: Data) -> String {
    #if canImport(CryptoKit)
    let bytes = SHA256.hash(data: data)
    #else
    var bytes = [UInt8](repeating: 0, count: 32)
    data.withUnsafeBytes { buffer in
        life_sha256(buffer.baseAddress, data.count, &bytes)
    }
    #endif
    let hex = Array("0123456789abcdef".utf8)
    var encoded = [UInt8]()
    encoded.reserveCapacity(64)
    for byte in bytes {
        encoded.append(hex[Int(byte >> 4)])
        encoded.append(hex[Int(byte & 0xf)])
    }
    return String(decoding: encoded, as: UTF8.self)
}

func encode<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
}

public struct Reference: Codable, Hashable, Sendable {
    public let library: UUID
    public let object: UUID
    public let revision: UUID?
    public let fragment: UUID?

    public init(library: UUID, object: UUID, revision: UUID? = nil, fragment: UUID? = nil) {
        self.library = library
        self.object = object
        self.revision = revision
        self.fragment = fragment
    }

    public var latest: Self { Self(library: library, object: object) }

    public var url: URL {
        var value = "lifeos://library/\(library)/object/\(object)?v=1"
        if let revision { value += "&revision=\(revision)" }
        if let fragment { value += "&fragment=\(fragment)" }
        // A fixed ASCII prefix and typed UUID components form a valid absolute URL.
        return URL(string: value)!
    }

    public init(url: URL) throws {
        let bad = LibraryError.invalidReference
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.scheme?.lowercased() == "lifeos", parts.host?.lowercased() == "library",
            parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
            !url.absoluteString.contains("%"), !url.absoluteString.contains("@")
        else { throw bad }
        let path = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard path.count == 4, path[0].isEmpty,
            ["object", "trail", "selection"].contains(path[2]),
            let library = UUID(uuidString: String(path[1])),
            let object = UUID(uuidString: String(path[3]))
        else { throw bad }
        var values = [String: String]()
        for item in parts.queryItems ?? [] {
            guard ["v", "revision", "fragment"].contains(item.name),
                let value = item.value, values.updateValue(value, forKey: item.name) == nil
            else { throw bad }
        }
        if let v = values["v"], v != "1" { throw LibraryError.unsupportedVersion }
        let revision = values["revision"].flatMap(UUID.init(uuidString:))
        let fragment = values["fragment"].flatMap(UUID.init(uuidString:))
        guard (values["revision"] == nil || revision != nil),
            (values["fragment"] == nil || (revision != nil && fragment != nil))
        else { throw bad }
        self.init(library: library, object: object, revision: revision, fragment: fragment)
    }
}

public enum Space: String, Codable, Sendable, CaseIterable {
    case personal, study, work, restricted
}

public enum Anchor: Codable, Sendable, Equatable {
    case media(startMS: Int, endMS: Int, track: String)
    case pdf(page: Int, x: Double, y: Double, width: Double, height: Double, rotation: Int)
    case text(block: UUID, utf16: Int, length: Int, prefix: String, suffix: String)
    case web(url: String, capturedMS: Int64, snapshot: String?)
    case record(container: String, key: String, field: String)
    case node(id: UUID)
}

public struct Fragment: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let quote: String
    public let anchor: Anchor
    public init(id: UUID = UUID(), quote: String, anchor: Anchor) {
        self.id = id
        self.quote = quote
        self.anchor = anchor
    }

    func validate(in content: Content) throws {
        let bad = LibraryError.invalidAnchor
        guard !quote.isEmpty else { throw bad }
        switch anchor {
        case let .text(_, start, length, prefix, suffix):
            let units = content.text.utf16.count
            guard start >= 0, start <= units, length > 0, length <= units - start,
                let range = Range(NSRange(location: start, length: length), in: content.text),
                quote.utf16.count == length,
                content.text.utf16.dropFirst(start).prefix(length).elementsEqual(quote.utf16),
                content.text[range].utf8.elementsEqual(quote.utf8),
                content.text[..<range.lowerBound].hasSuffix(prefix),
                content.text[range.upperBound...].hasPrefix(suffix)
            else { throw bad }
        case let .media(start, end, track):
            guard start >= 0, end > start, !track.isEmpty else { throw bad }
        case let .pdf(page, x, y, width, height, rotation):
            guard page > 0, x >= 0, y >= 0, width > 0, height > 0,
                x + width <= 1.000000001, y + height <= 1.000000001,
                [0, 90, 180, 270].contains(rotation) else { throw bad }
        case let .web(raw, _, snapshot):
            guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
                ["https", "http"].contains(scheme), url.host != nil, url.user == nil, url.password == nil,
                snapshot == nil || snapshot == content.original else { throw bad }
        case let .record(container, key, field):
            guard !container.isEmpty, !key.isEmpty, !field.isEmpty else { throw bad }
        case .node: break
        }
    }
}

public struct Edge: Codable, Equatable, Sendable {
    public let from: Reference
    public let to: Reference
    public let kind: String
    public let status: String
    public init(from: Reference, to: Reference, kind: String, status: String = "unverified") {
        self.from = from
        self.to = to
        self.kind = kind
        self.status = status
    }
}

public struct Content: Codable, Equatable, Sendable {
    public var title: String
    public var text: String
    public var fragments: [Fragment]
    public var links: [Reference]
    public var edge: Edge?
    public var fields: [String: String]
    public var payload: Data?
    public var original: String?
    public var occurredMS: Int64?
    public var timeZone: String?
    public var validFromMS: Int64?
    public var validUntilMS: Int64?
    public var knownMS: Int64?
    public var precision: String?
    public var uncertaintyMS: Int64?

    public init(title: String, text: String = "", fragments: [Fragment] = [], links: [Reference] = [],
        edge: Edge? = nil, fields: [String: String] = [:], payload: Data? = nil, original: String? = nil,
        occurredMS: Int64? = nil, timeZone: String? = nil, validFromMS: Int64? = nil,
        validUntilMS: Int64? = nil, knownMS: Int64? = nil, precision: String? = nil, uncertaintyMS: Int64? = nil
    ) {
        self.title = title
        self.text = text
        self.fragments = fragments
        self.links = links
        self.edge = edge
        self.fields = fields
        self.payload = payload
        self.original = original
        self.occurredMS = occurredMS
        self.timeZone = timeZone
        self.validFromMS = validFromMS
        self.validUntilMS = validUntilMS
        self.knownMS = knownMS
        self.precision = precision
        self.uncertaintyMS = uncertaintyMS
    }

    var targets: [Reference] { links + (edge.map { [$0.from, $0.to] } ?? []) }
    public var deleted: Bool { fields["deleted"] == "true" }
    var excluded: Bool { deleted || ["excluded", "quarantined", "lockedOut"].contains(fields["memory"]) }
}

public struct Record: Codable, Equatable, Identifiable, Sendable {
    public let library: UUID
    public let id: UUID
    public let kind: String
    public let space: Space
    public let schema: Int
    public let content: Content
    public let revision: UUID
    public let previous: UUID?
    public let author: String
    public let reason: String
    public let recordedMS: Int64

    public var ref: Reference { Reference(library: library, object: id, revision: revision) }
    public func ref(_ fragment: UUID) -> Reference {
        Reference(library: library, object: id, revision: revision, fragment: fragment)
    }
}

public enum Change: Codable, Sendable, Equatable {
    case create(id: UUID = UUID(), kind: String, space: Space = .personal, content: Content, schema: Int = 1)
    case insert(id: UUID, revision: UUID, kind: String, space: Space = .personal, content: Content, schema: Int = 1)
    case revise(base: Reference, content: Content)
}

/// Constructed by the trusted host. A URL, model response or imported document is never authority.
public enum Access: Sendable, Equatable {
    case owner
    case selection([Reference])
}

public struct Excerpt: Codable, Equatable, Sendable {
    public let ref: Reference
    public let text: String
    public let kind: String
}

public enum Resolution: Sendable, Equatable {
    case exact(Excerpt), historical(Excerpt), offline, deleted, unavailable, wrongLibrary, invalid
}
