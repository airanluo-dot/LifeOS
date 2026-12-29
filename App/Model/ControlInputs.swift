import Foundation
import LifeAgent
import LifeCore

/// Source membership is always a precise, versioned identity. Display order
/// affects node ordinals; equal titles or equal quotes never collapse pins.
struct ControlInputDraft {
    private(set) var inputs: [Reference] = []

    init(selection: [Reference]) {
        for item in selection where !inputs.contains(item) { inputs.append(item) }
    }

    mutating func add(_ ref: Reference) {
        guard inputs.count < 64, !inputs.contains(ref), ref.revision != nil else { return }
        inputs.append(ref)
    }

    mutating func move(_ index: Int, by delta: Int) {
        guard inputs.indices.contains(index), inputs.indices.contains(index + delta) else { return }
        inputs.swapAt(index, index + delta)
    }

    mutating func remove(_ ref: Reference) { inputs.removeAll { $0 == ref } }

    /// Only the separately created example library exposes this convenience.
    /// Follow its real relation endpoints. The unapproved duplicate recording
    /// fragment and the private note are never selected.
    static func example(in owner: Library) async throws -> [Reference] {
        let records = try await owner.list(kind: "relation", limit: 1_000)
        let edges = records.filter {
            $0.author == "user" && $0.reason == "Install isolated synthetic study example" && $0.content.edge?.kind == "cites"
        }.compactMap(\.content.edge)
        guard edges.count == 2, edges[0].from == edges[1].from else { throw ControlFailure.invalidScope }
        let refs = edges.map(\.to) + [edges[0].from]
        let projection = try await owner.projected(ScopedSelection(refs, spaces: [.study]))
        return try ["audio", "pdf", "claim"].map { kind in
            guard let source = projection.first(where: { $0.kind == kind }) else { throw ControlFailure.invalidScope }
            return source.ref
        }
    }

    static func search(_ text: String, library: Library, offset: Int) async throws -> [Excerpt] {
        let hits = try await library.search(text, limit: 30, offset: offset)
        var allowed = [Excerpt]()
        for hit in hits {
            try Task.checkCancellation()
            if let value = try? await library.excerpt(hit.ref, as: .selection([hit.ref])) { allowed.append(value) }
        }
        return allowed
    }
}
