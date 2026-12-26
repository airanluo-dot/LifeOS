import Foundation
import Testing
@testable import LifeCore

struct Fixture: Sendable {
    let dir: URL
    let db: Library
    let file: URL
    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        file = dir.appendingPathComponent("library.sqlite")
        db = try Library(at: file)
    }
    func cleanup() { try? FileManager.default.removeItem(at: dir) }
}

@Suite("Immutable references and command boundaries")
struct StoreTests {
    @Test func referenceGrammar() throws {
        let ref = Reference(library: UUID(), object: UUID(), revision: UUID(), fragment: UUID())
        #expect(try Reference(url: ref.url) == ref)
        #expect(try Reference(url: ref.latest.url) == ref.latest)
        for kind in ["object", "trail", "selection"] {
            let url = try #require(URL(string: "lifeos://library/\(ref.library)/\(kind)/\(ref.object)"))
            #expect(try Reference(url: url) == ref.latest)
        }
        let base = ref.latest.url.absoluteString
        for string in [base + "&fragment=\(UUID())", base + "&v=2", base + "&secret=1", base + "#path",
                       base + "&revision=0", base.replacingOccurrences(of: "?v=1", with: "?v=3"),
                       base.replacingOccurrences(of: "//library", with: "//a:b@library"),
                       base.replacingOccurrences(of: "//library", with: "//library:80"),
                       base.replacingOccurrences(of: "object", with: "objects")] {
            let url = try #require(URL(string: string))
            #expect(throws: LibraryError.self) { try Reference(url: url) }
        }
        #expect(digest(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func identityAndConcurrentUpdates() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let other = try Library(at: f.file)
        let request = UUID()
        let data = Data([0, 255, 0, 0])
        let draft = Content(title: "同名", text: "最初", original: digest(data))
        let changes: [Change] = [.create(kind: "note", content: draft), .create(kind: "note", content: draft)]
        let records = try await f.db.commit(changes, originals: [data], reason: "import", request: request)
        #expect(records[0].id != records[1].id)
        #expect(try await f.db.duplicates(of: digest(data)).count == 2)
        let replay = try await other.commit(changes, originals: [data], reason: "import", request: request)
        #expect(records == replay)
        await #expect(throws: LibraryError.repeatedRequest) {
            try await other.commit(changes, reason: "different", request: request)
        }
        let first = records[0]
        let change: Change = .revise(base: first.ref, content: Content(title: "New"))
        let result = await withTaskGroup(of: Bool.self) { group in
            for store in [other, f.db] {
                group.addTask { (try? await store.commit([change], reason: "edit")) != nil }
            }
            var wins = 0
            for await won in group where won { wins += 1 }
            return wins
        }
        #expect(result == 1)
        let current = try await other.latest(first.ref)
        #expect(current.previous == first.revision)
        #expect(try await f.db.read(first.ref) == first)
        let reverted = try await f.db.restoreRevision(first.ref, replacing: current.ref)
        #expect(reverted.content == draft)
        #expect(reverted.revision != first.revision)
        let redone = try await other.restoreRevision(current.ref, replacing: reverted.ref)
        #expect(redone.content == current.content)
        #expect(try await f.db.history(first.ref).count == 4)
    }

    @Test func atomicFailureAndRetry() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let data = Data(), request = UUID()
        let item = try ImportItem(name: "zero.zz", data: data)
        await #expect(throws: LibraryError.cancelled) {
            try await f.db.commit([item.change], originals: [data], reason: "import", request: request,
                                  beforeCommit: { throw LibraryError.cancelled })
        }
        #expect(try await f.db.duplicates(of: digest(data)).isEmpty)
        #expect(try await f.db.list().isEmpty)
        let record = try await f.db.commit([item.change], originals: [data], reason: "import", request: request)[0]
        #expect(try await f.db.original(record.ref) == data)
        await #expect(throws: LibraryError.offline) {
            try await f.db.commit([.create(kind: "note", content: Content(title: "rollback")),
                                   .create(kind: "file", content: Content(title: "missing", original: digest(Data([1]))))],
                                  reason: "import")
        }
        #expect(try await f.db.search("rollback").isEmpty)
    }

    @Test func strictMediaAndTextAnchors() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let cues = try ImportItem.cues("WEBVTT\r\n\r\n00:18.000 --> 00:24.000\r\n先试两周")
        #expect(cues.first?.anchor == .media(startMS: 18000, endMS: 24000, track: "main"))
        for token in ["-1:01", "00:60", "99999999999999999:00:00", "00:24"] {
            #expect(throws: LibraryError.self) { try ImportItem.cues("\(token).000 --> 00:24.000\nfail") }
        }
        for path in ["..", "/tmp/name.md", "a/b", "a\\b", "a\0b"] {
            #expect(throws: LibraryError.self) { try ImportItem(name: path, data: Data()) }
        }
        let bad: [Anchor] = [.media(startMS: 1, endMS: 1, track: "a"),
            .pdf(page: 1, x: 0.9, y: 0, width: 0.2, height: 0.1, rotation: 0),
            .text(block: UUID(), utf16: Int.max, length: Int.max, prefix: "", suffix: ""),
            .text(block: UUID(), utf16: 1, length: 2, prefix: "", suffix: "")]
        for anchor in bad {
            let c = Content(title: "Text", text: "😀计划", fragments: [Fragment(quote: "计划", anchor: anchor)])
            await #expect(throws: LibraryError.invalidAnchor) {
                try await f.db.commit([.create(kind: "note", content: c)], reason: "bad")
            }
        }
        let good = Fragment(quote: "计划", anchor: .text(block: UUID(), utf16: 2, length: 2, prefix: "😀", suffix: ""))
        let c = Content(title: "Text", text: "😀计划", fragments: [good])
        let record = try await f.db.commit([.create(kind: "note", content: c)], reason: "ok")[0]
        #expect(try await f.db.search("😀计划").first?.ref == record.ref)
        #expect(try await f.db.search("计划").first?.ref == record.ref(good.id))
    }

    @Test func privateAndDerivedDataFailClosed() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let records = try await SampleLibrary.populate(f.db)
        let audio = records[0], secret = records[3]
        let a = audio.ref(audio.content.fragments[0].id), b = audio.ref(audio.content.fragments[1].id)
        let grant = Access.selection([b, secret.ref])
        #expect(try await f.db.search("先试两周", as: grant).map(\.ref) == [b])
        #expect(try await f.db.neighbors(b, as: grant).isEmpty)
        #expect(try await f.db.search("私人", as: grant).isEmpty)
        for ref in [a, audio.ref, b.latest, secret.ref, Reference(library: UUID(), object: UUID())] {
            #expect(await f.db.resolve(ref, as: grant) == .unavailable)
        }
        let derived = try await f.db.commit([.create(kind: "summary", content:
            Content(title: "Summary", text: "derived", links: [b]))], reason: "derive")[0]
        #expect(try await f.db.excerpt(derived.ref, as: .selection([derived.ref])).text == "derived")
        var content = audio.content
        content.fields["memory"] = "excluded"
        try await f.db.commit([.revise(base: audio.ref, content: content)], reason: "exclude")
        #expect(await f.db.resolve(b, as: grant) == .unavailable)
        #expect(await f.db.resolve(derived.ref, as: .selection([derived.ref])) == .unavailable)
        #expect(try await f.db.read(b) == audio)
    }
}
