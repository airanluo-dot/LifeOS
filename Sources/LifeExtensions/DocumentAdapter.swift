import Foundation
import LifeCore

/// Immutable preview, tied to a specific approval generation. No extension
/// receives the library handle, even when its import is committed.
public struct ModuleImport: Sendable {
    public let id: UUID
    public let request: UUID
    public let kind: String
    public let space: Space
    public let content: Content
    fileprivate let target: Library?
    fileprivate let source: Data
    fileprivate let module: String
    fileprivate let epoch: UUID
}

public struct NativeRow: Sendable, Equatable, Identifiable {
    public var id: Reference { ref }
    public let label: String
    public let value: String
    public let ref: Reference
}

/// Render using native labels and buttons in the trusted owner's interface.
/// Do not pass this owner view to an agent. Use invoke for selected evidence.
public struct NativeCard: Sendable, Equatable {
    public let title: String
    public let rows: [NativeRow]
    public let links: [Reference]
    public let isFallback: Bool
}

private struct Projection: Codable {
    let format: Int
    let fields: [String: UUID]
}

extension ExtensionCatalog {
    public func prepareImport(
        _ data: Data, module id: String, space: Space = .personal, links: [Reference] = [],
        in library: Library? = nil
    ) throws -> ModuleImport {
        let activation = try grant(id, .importDocument)
        let manifest = activation.current.manifest
        let input = try BoundedJSON.object(data, maximum: 1_048_576, invalid: .malformedDocument)
        guard links.count <= 64 else { throw ModuleError.quota }
        guard links.allSatisfy({ $0.revision != nil && (library == nil || $0.library == library?.id) }),
              let title = input[manifest.titleKey] as? String, ModuleManifest.validLabel(title, max: 1024)
        else { throw ModuleError.malformedDocument }

        var ids: [String: UUID] = [:]
        var fragments: [Fragment] = []
        var body = ""
        for field in manifest.fields {
            try Task.checkCancellation()
            guard let quote = input[field.key] as? String, !quote.utf8.contains(0),
                  !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw ModuleError.malformedDocument }
            // U+2029 creates a boundary even after a carriage return. No
            // normalization of source text or searching by quote is involved.
            let leading = body.isEmpty ? "" : "\u{2029}"
            let trailing = fragments.count + 1 < manifest.fields.count ? "\u{2029}" : ""
            body += leading
            let fragment = Fragment(quote: quote, anchor: .text(
                block: UUID(), utf16: body.utf16.count, length: quote.utf16.count,
                prefix: leading, suffix: trailing
            ))
            ids[field.key] = fragment.id
            fragments.append(fragment)
            body += quote
        }

        let metadata = ["module.id": id, "module.version": String(manifest.version),
                        "module.sha256": activation.current.checksum]
        let payload = try JSONEncoder().encode(Projection(format: 1, fields: ids))
        let content = Content(title: title, text: body, fragments: fragments, links: links,
                              fields: metadata, payload: payload, original: digest(data))
        return ModuleImport(id: UUID(), request: UUID(), kind: manifest.kind, space: space,
                            content: content, target: library,
                            source: data, module: id, epoch: activation.epoch)
    }

    @discardableResult
    public func commit(_ preview: ModuleImport, to library: Library) async throws -> Record {
        if let target = preview.target, target !== library { throw ModuleError.stalePreview }
        let activation = try grant(preview.module, .importDocument, epoch: preview.epoch)
        let manifest = activation.current.manifest
        let change = Change.create(id: preview.id, kind: manifest.kind, space: preview.space,
                                   content: preview.content, schema: manifest.schema)
        let result = try await library.commit(
            [change], originals: [preview.source], author: "extension:" + manifest.id,
            reason: "Import v\(manifest.version)", request: preview.request,
            beforeCommit: writeGuard(manifest.id, preview.epoch)
        )
        guard let record = result.first else { throw ModuleError.integrity }
        return record
    }

    public func render(_ record: Record) -> NativeCard {
        let content = record.content
        func fallback() -> NativeCard {
            let body = NativeRow(label: "", value: content.text, ref: record.ref)
            let rows = content.fragments.map { NativeRow(label: "", value: $0.quote, ref: record.ref($0.id)) }
            let matches = rows.map(\.value).joined(separator: "\u{2029}").utf8.elementsEqual(content.text.utf8)
            return NativeCard(title: content.title, rows: matches && !rows.isEmpty ? rows : [body],
                              links: content.links, isFallback: true)
        }

        guard let id = content.fields["module.id"], let manifest = try? grant(id, .render).current.manifest,
              manifest.kind == record.kind, manifest.schema == record.schema,
              let data = content.payload, data.count <= 32_768,
              let projection = try? JSONDecoder().decode(Projection.self, from: data),
              projection.format == 1, projection.fields.count == manifest.fields.count,
              content.fragments.count == manifest.fields.count
        else { return fallback() }

        var rows: [NativeRow] = []
        for field in manifest.fields {
            guard let fragmentID = projection.fields[field.key],
                  let part = content.fragments.first(where: { $0.id == fragmentID })
            else { return fallback() }
            rows.append(NativeRow(label: field.label, value: part.quote, ref: record.ref(fragmentID)))
        }
        guard Set(rows.map(\.ref)).count == rows.count,
              rows.map(\.value).joined(separator: "\u{2029}").utf8.elementsEqual(content.text.utf8)
        else { return fallback() }
        return NativeCard(title: content.title, rows: rows, links: content.links, isFallback: false)
    }

    /// Return the exact original, including fields this host doesn't understand.
    /// Owner-only. This does not convert later edits into a guessed source format.
    public func exportOriginal(_ record: Record, from library: Library) async throws -> Data {
        guard let id = record.content.fields["module.id"] else { throw ModuleError.unavailable }
        do {
            let lease = try grant(id, .exportOriginal)
            guard record.kind == lease.current.manifest.kind, record.library == library.id,
                  try await library.read(record.ref) == record else {
                throw ModuleError.denied
            }
            let bytes = try await library.original(record.ref)
            guard digest(bytes) == record.content.original else { throw ModuleError.integrity }
            _ = try grant(id, .exportOriginal, epoch: lease.epoch)
            try recordAccess(id, .exportOriginal, allowed: true)
            return bytes
        } catch {
            try recordAccess(id, .exportOriginal, allowed: false)
            throw error
        }
    }
}
