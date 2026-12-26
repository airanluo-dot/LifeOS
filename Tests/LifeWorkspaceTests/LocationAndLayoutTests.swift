import Foundation
import LifeCore
import Testing
@testable import LifeWorkspace

@Test func normalizedPDFRegionsRoundTripCropOffsetsRotationAndClipping() throws {
    let crop = CGRect(x: 35, y: 22, width: 600, height: 800)
    let chosen = CGRect(x: 95, y: 422, width: 180, height: 40)
    for rotation in [0, 90, 180, 270] {
        let anchor = try PDFRegion.anchor(rect: chosen, page: 2, box: crop, rotation: rotation)
        #expect(anchor == .pdf(page: 2, x: 0.1, y: 0.5, width: 0.3, height: 0.05, rotation: rotation))
        let restored = try PDFRegion.rect(for: anchor, box: crop, page: 2, rotation: rotation)
        #expect(restored == chosen)
        #expect(throws: LibraryError.invalidAnchor) {
            try PDFRegion.rect(for: anchor, box: crop, page: 1, rotation: rotation)
        }
        #expect(throws: LibraryError.invalidAnchor) {
            try PDFRegion.rect(for: anchor, box: crop, page: 2, rotation: (rotation + 90) % 360)
        }
    }
    let clipped = try PDFRegion.anchor(rect: CGRect(x: 0, y: 0, width: 95, height: 102),
                                      page: 1, box: crop, rotation: 0)
    #expect(clipped == .pdf(page: 1, x: 0, y: 0, width: 0.1, height: 0.1, rotation: 0))
    #expect(throws: LibraryError.invalidAnchor) {
        try PDFRegion.anchor(rect: CGRect(x: 1, y: 1, width: 10, height: 5), page: 1, box: crop, rotation: 0)
    }
}

@Test func boardPositionsAreIndependentAndPortable() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let library = try Library(at: folder.appendingPathComponent("board.sqlite"))
    let content = Content(title: "A", text: "B")
    let source = try await library.commit([.create(kind: "note", content: content)], reason: "input")[0]
    let base = try await library.commit([
        .create(kind: "canvas", content: Content(title: "Canvas", links: [source.ref, source.ref]))
    ], reason: "two placements")[0]
    var board = try BoardLayout(record: base)
    #expect(board.nodes[0].id != board.nodes[1].id)
    let a = board.nodes[0], b = board.nodes[1]
    let selected = board.selection(intersecting: a.rect)
    #expect(selected == [a.id])
    board.move(selected, by: CGSize(width: 5, height: 20))
    #expect(board.nodes[0].x == a.x + 5)
    #expect(board.nodes[1] == b)
    board.group([a.id, b.id], together: true)
    #expect(board.selection(intersecting: a.rect) == [a.id, b.id])
    board.move(selected, by: CGSize(width: 6, height: 10))
    #expect(board.nodes[1].x == b.x + 6)
    board.align([a.id, b.id], horizontally: true)
    #expect(board.nodes[0].y == board.nodes[1].y)
    let update = try board.updating(base)
    let saved = try await library.commit([.revise(base: base.ref, content: update)], reason: "layout")[0]
    #expect(try await library.latest(source.ref) == source)
    let archive = folder.appendingPathComponent("archive")
    try await library.export(to: archive)
    let restored = try await Library.restore(from: archive, to: folder.appendingPathComponent("restored.sqlite"))
    let decoded = try BoardLayout(record: try await restored.read(saved.ref))
    #expect(decoded == board)
    var moved = decoded
    moved.remove([a.id])
    #expect(moved.nodes.count == 1)
    #expect(try await restored.latest(source.ref) == source)
}

@Test func reportLinksNeverActivateUntrustedMarkup() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let library = try Library(at: folder.appendingPathComponent("links.sqlite"))
    let inputs = try await library.commit([
        .create(kind: "note", content: Content(title: "A")),
        .create(kind: "note", content: Content(title: "B"))
    ], reason: "inputs")
    let body = "原文 [2] + [1] 🙂 [999] [0] [x](https://example.invalid) lifeos://bad"
    let content = Content(title: "Report", text: body, links: inputs.map(\.ref))
    let artifact = try await library.commit([
        .create(kind: "artifact", content: content)
    ], author: "agent.local", reason: "output")[0]
    let rendered = ReportLinks.body(artifact)
    #expect(String(rendered.characters) == body)
    #expect(rendered.runs.compactMap { $0.link } == [inputs[1].ref.url, inputs[0].ref.url])
    let arbitrary = try await library.commit([.create(kind: "note", content: content)], reason: "data")[0]
    #expect(ReportLinks.body(arbitrary).runs.compactMap { $0.link }.isEmpty)
}

@MainActor
@Test func inspectorFollowsPinnedDirectionInsteadOfTurningEveryRelationIntoSupport() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let shelf = LibraryShelf(root: folder)
    let library = try await shelf.create(name: "study", sample: true)
    let window = Workspace(shelf: shelf)
    window.activate(library)
    let claim = try #require(try await library.store.list(kind: "claim").first)
    let audio = try #require(try await library.store.list(kind: "audio").first)
    let first = audio.ref(audio.content.fragments[0].id)
    let second = audio.ref(audio.content.fragments[1].id)
    let inbound = try await InspectionRequest(ref: second, pane: .incoming, generation: 0).load(in: library.store)
    #expect(inbound.relations.count == 1)
    #expect(inbound.relations[0].content.edge?.kind == "cites")
    #expect(inbound.relations[0].content.edge?.from == claim.ref)
    let other = try await InspectionRequest(ref: first, pane: .incoming, generation: 0).load(in: library.store)
    #expect(other.relations.isEmpty)
    var cues = audio.content.fragments.compactMap(Cue.init)
    cues[1].text = "先试三周"
    try await window.updateTranscript(cues, of: audio, reason: "Correction")
    let check = try await InspectionRequest(ref: claim.ref, pane: .verification, generation: 1).load(in: library.store)
    #expect(check.changed == [second])
    let old = try await InspectionRequest(ref: second, pane: .versions, generation: 1).load(in: library.store)
    #expect(old.relocation?.status == .changed)
    #expect(old.history.count == 2)
    let affected = try await InspectionRequest(ref: second, pane: .verification, generation: 1).load(in: library.store)
    #expect(affected.impacted == [claim.ref])
}

@MainActor
@Test func decliningRequestClearsTheLiveTicketAndNeverRestartsOnReopen() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let shelf = LibraryShelf(root: folder)
    let library = try await shelf.create(name: "review", sample: true)
    let window = Workspace(shelf: shelf)
    window.activate(library)
    let claim = try #require(try await library.store.list(kind: "claim").first)
    try await window.review.prepare([claim.ref], in: library, using: .sources)
    let id = try #require(window.review.ticket?.id)
    #expect(library.liveRuns == [id])
    try await window.review.revoke()
    #expect(library.liveRuns.isEmpty)
    #expect(window.review.ticket == nil)
    #expect(window.review.excerpts.isEmpty)
    let run = try await library.store.read(Reference(library: library.store.id, object: id))
    #expect(run.content.fields["state"] == "cancelled")
    #expect(run.content.fields["send"] == "denied")
    let next = Workspace(shelf: shelf)
    next.activate(try await shelf.reopen(library.location.id))
    #expect(!next.review.isActive)
    #expect(try await library.store.list(kind: "artifact").isEmpty)
}
