import Foundation

/// V1 adds no executable entry points. A capability is a host operation,
/// never ambient permission to read a library, contact a service, or run code.
public enum Capability: String, Codable, CaseIterable, Sendable {
    case importDocument, render, exportOriginal, readSelection, observeChanges
}

public enum ModuleError: Error, Sendable, Equatable {
    case malformedManifest, incompatibleAPI, malformedDocument, quota
    case denied, unavailable, versionConflict, stalePreview, invalidCursor
    case damagedCatalog, staleCatalog, integrity
}

public struct ModuleManifest: Decodable, Sendable, Equatable, Identifiable {
    public struct Compatibility: Decodable, Sendable, Equatable {
        public let min: Int
        public let max: Int
    }

    public struct Field: Decodable, Sendable, Equatable {
        public let key: String
        public let label: String
    }

    public static let hostAPI = 1
    public let api: Compatibility
    public let id: String
    public let version: Int
    public let name: String
    public let kind: String
    public let schema: Int
    public let capabilities: Set<Capability>
    public let titleKey: String
    public let fields: [Field]

    public var tool: String? {
        capabilities.contains(.readSelection) ? id + ".readSelection" : nil
    }

    /// This is also the validation path used on install and catalog reload.
    /// Unrecognized manifest fields are rejected, unlike unrecognized data fields.
    public static func decode(_ data: Data) throws -> Self {
        let root = try BoundedJSON.object(data, maximum: 32 * 1024, invalid: .malformedManifest)
        guard let manifest = try? JSONDecoder().decode(Self.self, from: data),
              Set(root.keys) == ["api", "id", "version", "name", "kind", "schema",
                                 "capabilities", "titleKey", "fields"],
              let range = root["api"] as? [String: Any], Set(range.keys) == ["min", "max"],
              let rows = root["fields"] as? [[String: Any]],
              rows.allSatisfy({ Set($0.keys) == ["key", "label"] }),
              let requested = root["capabilities"] as? [String],
              requested.count == manifest.capabilities.count, !requested.isEmpty,
              !manifest.capabilities.contains(.observeChanges) || manifest.capabilities.contains(.readSelection)
        else { throw ModuleError.malformedManifest }

        let parts = manifest.id.split(separator: ".", omittingEmptySubsequences: false)
        guard (3...8).contains(parts.count), manifest.id.utf8.count <= 120,
              parts.allSatisfy({ validKey(String($0), in: "abcdefghijklmnopqrstuvwxyz0123456789-") }),
              manifest.kind.hasPrefix(manifest.id + "."), manifest.kind.utf8.count <= 160,
              validKey(String(manifest.kind.dropFirst(manifest.id.count + 1))),
              (1...1_000_000).contains(manifest.version),
              (1...1_000_000).contains(manifest.schema),
              validLabel(manifest.name), validKey(manifest.titleKey),
              (1...32).contains(manifest.fields.count),
              manifest.fields.allSatisfy({ validKey($0.key) && validLabel($0.label) }),
              Set([manifest.titleKey] + manifest.fields.map(\.key)).count == manifest.fields.count + 1,
              manifest.api.min > 0, manifest.api.min <= manifest.api.max
        else { throw ModuleError.malformedManifest }
        guard (manifest.api.min...manifest.api.max).contains(hostAPI) else {
            throw ModuleError.incompatibleAPI
        }
        return manifest
    }

    func agreesWithSchema(of other: ModuleManifest) -> Bool {
        schema != other.schema || (titleKey == other.titleKey && fields.map(\.key) == other.fields.map(\.key))
    }

    private static func validKey(
        _ key: String,
        in alphabet: String = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"
    ) -> Bool {
        guard let first = key.utf8.first, (65...90).contains(first) || (97...122).contains(first),
              key.utf8.count <= 64 else { return false }
        return key.utf8.allSatisfy { alphabet.utf8.contains($0) }
    }

    static func validLabel(_ label: String, max: Int = 160) -> Bool {
        label.utf8.count <= max && !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !label.unicodeScalars.contains {
                $0.properties.isBidiControl || $0.properties.generalCategory == .control
                    || CharacterSet.newlines.contains($0)
            }
    }
}
