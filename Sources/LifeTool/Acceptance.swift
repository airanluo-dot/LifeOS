import Foundation
import LifeCore
import LifeAgent

/// Runs only against a newly created synthetic library. No existing library can be supplied.
enum Acceptance {
    static func run(at root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let store = try Library(at: root.appendingPathComponent("Library.sqlite"))
        let sample = try await SampleLibrary.populate(store)
        let audio = sample[0], pdf = sample[1], secret = sample[3], claim = sample[4]
        let first = audio.ref(audio.content.fragments[0].id), second = audio.ref(audio.content.fragments[1].id)
        let region = pdf.ref(pdf.content.fragments[0].id)
        let refs = [second, region, claim.ref]
        try require(first != second, "A: repeated quote")
        try require(try await store.read(second).content.fragments[1].anchor ==
            .media(startMS: 75_000, endMS: 80_000, track: "main"), "A: second time range")
        try require(try await store.neighbors(claim.ref).count == 2, "C: forward references")
        try require(try await store.neighbors(second).map(\.ref) == [sample[5].ref], "C: reverse references")

        var selection = CollectionState()
        for ref in refs { selection.add(ref) }
        let path = [claim.ref, sample[5].ref, second]
        let visits = path.map { Visit(ref: $0, view: "library", reason: "cites") }
        let steps = String(decoding: try JSONEncoder().encode(visits), as: UTF8.self)
        let saved = try await store.commit([
            .create(kind: "bookmark", content: Content(title: "第二次提及", text: "课程原话", links: [second])),
            .create(kind: "selection", content: try selection.frozen(title: "复核材料")),
            .create(kind: "trail", content: Content(title: "从决定到原音", links: path, fields: ["visits": steps]))
        ], reason: "D: save context")
        let scope = Access.selection(refs)
        for denied in [secret.ref, first, audio.ref] {
            try require(await store.resolve(denied, as: scope) == .unavailable, "D: scope")
        }
        let engine = ReviewEngine(library: store)
        let ticket = try await engine.prepare(inputs: selection.items)
        let result = try await engine.approve(ticket, read: true, draft: true, send: false)
        try require(result.run.content.fields["externalCalls"] == "0" &&
            result.run.content.fields["send"] == "denied", "E: denied send")
        try require(result.artifact.content.text.contains("试行") && result.artifact.content.text.contains("证据不足")
            && result.artifact.content.links == refs, "E: citations")

        let decision = try await store.commit([.create(kind: "decision", content: Content(title: "新的决定",
            text: "从下周起改为周六", fields: ["origin": "user", "confirmed": "true"]))], reason: "F: correction")[0]
        var revised = audio.content
        let replacement = Fragment(id: audio.content.fragments[1].id, quote: "先试两周，再决定",
                                   anchor: audio.content.fragments[1].anchor)
        revised.fragments = [replacement, audio.content.fragments[0]]
        revised.text = revised.fragments.map(\.quote).joined(separator: "\n")
        try await store.commit([
            .create(kind: "relation", content: Content(title: "调整复习时间",
                edge: Edge(from: decision.ref, to: claim.ref, kind: "supersedes", status: "confirmed"))),
            .revise(base: audio.ref, content: revised)
        ], reason: "F: reorder and correct transcript")
        let affected = try await store.impacted(by: second)
        try require(affected.contains(claim.ref) && affected.contains(result.artifact.ref), "F: dependencies")
        let archive = root.appendingPathComponent("Study.lifeos")
        try await store.export(to: archive)
        let restored = try await Library.restore(from: archive, to: root.appendingPathComponent("Restored.sqlite"))
        try await restored.rebuild()
        let report = try await restored.check()
        try require(report.issueCount == 0, "G: integrity")
        let originalRecords = try await store.changes(after: 0, limit: 1000).map(\.1)
        let restoredRecords = try await restored.changes(after: 0, limit: 1000).map(\.1)
        try require(originalRecords == restoredRecords, "G: all fields, versions and ordered references")
        try require(try await restored.read(saved[1].ref).content.links == refs, "G: selection")
        try require(try await restored.read(saved[2].ref).content.links == path, "G: trail")
        try require(try await restored.read(saved[0].ref).content.links == [second], "G: bookmark")
        try require(try await restored.read(result.review.ref) == result.review, "G: provenance")
        try require(try await restored.read(second) == audio, "G: historical citation")
        try require(await restored.resolve(secret.ref, as: .selection([secret.ref])) == .unavailable, "G: privacy")
        for ref in [audio.ref, pdf.ref] {
            let original = try await store.original(ref)
            try require(try await restored.original(ref) == original, "G: original bytes")
        }
        try await restored.export(to: root.appendingPathComponent("RoundTrip.lifeos"))
        try json(["library": store.id.uuidString, "second": second.url.absoluteString, "pdf": region.url.absoluteString,
                  "decision": decision.ref.url.absoluteString, "report": result.artifact.ref.url.absoluteString,
                  "versions": String(report.revisions), "externalCalls": "0", "provider": "local source comparison",
                  "scope": "Swift core A-G, synthetic data, no UI or generative inference"])
    }
}
