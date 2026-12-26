import Foundation
import LifeCore
import Testing
@testable import LifeWorkspace

@MainActor
@Test func aHundredVisitsWithABranchSurviveAnIndependentWindowRestore() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let shelf = LibraryShelf(root: folder)
    let library = try await shelf.create(name: "Research")
    let window = Workspace(shelf: shelf)
    window.activate(library)
    let records = try await library.store.commit(try (0..<30).map { index in
        let text = "🎓 证据 \(index)"
        let excerpt = try TextAnchors.make(text, range: (text as NSString).range(of: "证据 \(index)"))
        return .create(kind: "note", content: Content(
            title: "Lecture \(index)", text: text, fragments: [excerpt], occurredMS: Int64(index) * 10_000
        ))
    }, reason: "Thirty sources")
    let sources = records.map { $0.ref($0.content.fragments[0].id) }
    let views: [Destination] = [.library, .timeline, .connections]
    for step in 0..<100 {
        let target = sources[step % sources.count]
        try await window.visit(target, reason: "Step \(step)", as: views[step % views.count])
        window.context.rememberPosition(scroll: Double(step * 10), zoom: 1.25)
        window.collect([target])
    }
    #expect(window.context.navigation.path.count == 100)
    #expect(window.selection == sources)
    window.back()
    let alternate = records[0].ref
    try await window.visit(alternate, reason: "Branch")
    window.back()
    #expect(window.context.navigation.branches.count == 2)
    window.forward(branch: 0)
    #expect(window.focus == sources[99 % 30])
    #expect(window.context.navigation.current?.scroll == 990)
    window.context.basket.move(from: 29, to: 0)
    #expect(window.selection[0] == sources[29])
    window.context.basket.undo()
    #expect(window.selection == sources)
    let state = window.context
    try await shelf.windows.save(state, window: window.window, revision: .max)
    let independent = LibraryShelf(root: folder)
    let restored = Workspace(shelf: independent)
    await restored.start(restoredWindow: window.window)
    #expect(restored.notice == nil)
    #expect(restored.context.basket == state.basket)
    #expect(restored.context.navigation == state.navigation)
    #expect(restored.context.navigation.current?.zoom == 1.25)
    restored.back()
    restored.forward(branch: 1)
    #expect(restored.focus == alternate)
    #expect(window.focus != alternate)
    let session = try #require(restored.session)
    try await restored.review.prepare(restored.selection, in: session, using: .sources)
    #expect(restored.review.ticket?.inputs == sources)
    #expect(restored.review.excerpts.map(\.ref) == sources)
    try await restored.review.revoke()
}

@MainActor
@Test func searchReturnsStablePinsAcrossResultPagesAndTimeViews() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let shelf = LibraryShelf(root: folder)
    let library = try await shelf.create(name: "Search")
    let rows = try await library.store.commit((0..<63).map { item in
        .create(kind: "note", content: Content(
            title: "Item \(item)", text: "Needle \(item)", occurredMS: Int64(1_000 - item)
        ))
    }, reason: "Search pages")
    var context = WindowContext()
    context.search = "needle"
    let query = BrowserQuery(context, generation: 0)
    let first = try await query.page(from: library.store)
    let second = try await query.page(from: library.store, offset: try #require(first.next))
    let pins = (first.rows + second.rows).map(\.id)
    #expect(second.next == nil)
    #expect(Set(pins).count == rows.count)
    let sameScope = try await library.store.search("needle", as: .selection(pins), limit: 100)
    #expect(pins == sameScope.map(\.ref))
    let narrower = try await library.store.search("needle", as: .selection([pins[4]]))
    #expect(narrower.map(\.ref) == [pins[4]])
    context.search = ""
    context.destination = .timeline
    let occurred = try await BrowserQuery(context, generation: 0).page(from: library.store)
    #expect(occurred.rows.first?.id == rows.first?.ref)
    context.recordedTime = true
    let recorded = try await BrowserQuery(context, generation: 0).page(from: library.store)
    #expect(recorded.rows.first?.id == rows.last?.ref)
}

@MainActor
@Test func failedBackupRestoreDoesNotReplaceOrRegisterAnyLibrary() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let shelf = LibraryShelf(root: folder)
    let old = try await shelf.create(name: "Original")
    let window = Workspace(shelf: shelf)
    window.activate(old)
    let note = try await window.write(.create(kind: "note", content: Content(title: "Saved")), reason: "Save")
    let backup = folder.appendingPathComponent("private.lifeosbackup")
    let password = UUID().uuidString
    try await old.store.backup(to: backup, password: password)
    do {
        try await window.restore(from: backup, password: UUID().uuidString)
        Issue.record("An invalid password should not restore a library")
    } catch BackupError.invalidOrUnauthenticated {}
    #expect(window.session === old)
    #expect(shelf.locations.count == 1)
    #expect(window.focus == note.ref)
    try await window.restore(from: backup, password: password)
    let new = try #require(window.session)
    #expect(new !== old)
    #expect(shelf.locations.count == 2)
    #expect(try await new.store.read(note.ref) == note)
    let catalog = try String(contentsOf: folder.appendingPathComponent("Libraries.json"), encoding: .utf8)
    #expect(!catalog.contains(password))
}

@Test func bothLanguagesHaveIdenticalFormatParametersAndAllLiteralKeys() throws {
    let base = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("App")
    func strings(_ language: String) throws -> [String: String] {
        let path = base.appendingPathComponent(language + ".lproj/Localizable.strings")
        var result: [String: String] = [:]
        for line in try String(contentsOf: path, encoding: .utf8).split(separator: "\n") {
            guard !line.hasPrefix("//"), !line.isEmpty else { continue }
            let pair = line.dropLast().components(separatedBy: " = ")
            try #require(pair.count == 2)
            let key = try JSONDecoder().decode(String.self, from: Data(pair[0].utf8))
            let value = try JSONDecoder().decode(String.self, from: Data(pair[1].utf8))
            #expect(!value.isEmpty)
            #expect(result[key] == nil)
            result[key] = value
        }
        return result
    }
    let en = try strings("en"), zh = try strings("zh-Hans")
    #expect(Set(en.keys) == Set(zh.keys))
    let format = try NSRegularExpression(pattern: "%(?:lld|d|f|@)")
    func tokens(_ s: String) -> [String] {
        format.matches(in: s, range: NSRange(s.startIndex..., in: s))
            .compactMap { Range($0.range, in: s) }.map { String(s[$0]) }
    }
    for (key, english) in en {
        #expect(tokens(english) == tokens(zh[key] ?? ""))
    }
    let literal = try NSRegularExpression(pattern: #"\b(?:tr|fmt)\("([^"]+)""#)
    let entries = try #require(FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil))
    for case let file as URL in entries where file.pathExtension == "swift" {
        let source = try String(contentsOf: file, encoding: .utf8)
        for match in literal.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            let range = try #require(Range(match.range(at: 1), in: source))
            let key = String(source[range])
            #expect(en[key] != nil && zh[key] != nil, "Missing localizations in \(file.lastPathComponent) for \(key)")
        }
    }
}
