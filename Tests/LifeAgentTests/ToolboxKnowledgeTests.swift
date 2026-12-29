import Foundation
import LifeCore
import Testing
@testable import LifeAgent

private func directory(_ parent: URL, _ name: String) throws -> URL {
    let url = parent.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func save(_ value: String, to folder: URL, as name: String) throws {
    try Data(value.utf8).write(to: folder.appendingPathComponent(name), options: .atomic)
}

private func call(_ session: ToolSession, query: String) async throws -> ToolResult {
    let data = try JSONSerialization.data(withJSONObject: ["query": query])
    return try await session.invoke(name: "lifeos_search", arguments: data)
}

@Suite("Knowledge snapshots, local-first provenance and explicit sync")
struct ToolboxKnowledgeTests {
    @Test func sourceVisibilityAndDepthRespectByteSeparators() throws {
        let manager = FileManager.default
        let root = try directory(manager.temporaryDirectory, UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        try save("HIDDEN", to: root, as: ".\u{301}hidden.md")
        let hidden = try directory(root, ".\u{301}folder")
        try save("HIDDEN", to: hidden, as: "article.json")
        try save("Visible", to: root, as: "visible.md")
        var reader = DirectorySource()
        let source = try reader.snapshot(root)
        #expect(source.documents.map(\.path) == ["visible.md"])
        #expect(source.skipped == 2)
        #expect(SourcePath.parent("lessons/\u{301}topic.md") == "lessons")
        #expect(!SourcePath.valid(String(repeating: "a/\u{301}", count: 16) + "topic.md"))
        let decoratedSeparator = "docs\\\u{301}nested"
        #expect(!SourcePath.validLabel(decoratedSeparator))
    }

    @Test func directoryToExactReferenceReviewAndPortableRecovery() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let root = try directory(f.directory, "External")
        let nested = try directory(root, "学习/课程")
        let md = "# 课程\n隐藏邻行\n先试两周\n先试两周\n"
        let json = #"[{"id":"topic","when":"周三晚复习"}]"#
        try save(md, to: nested, as: "课程记录.md")
        try save(json, to: root, as: "Plan.json")
        try save("SHOULD NEVER BE IMPORTED", to: root, as: ".private.md")
        try save("ignore", to: root, as: "photo.png")
        let base = KnowledgeBase(library: f.library)
        let preview = try await base.preview(directory: root, name: "教学资料")
        #expect(preview.skipped == 2)
        #expect(preview.suggested.count == 2)
        #expect(try await base.bindings().isEmpty)
        try save("# Changed after preview", to: nested, as: "课程记录.md")
        let sync = try await base.commit(preview, selected: preview.suggested)
        let repeated = try await base.commit(preview, selected: preview.suggested)
        #expect(repeated.binding == sync.binding)
        #expect(repeated.records == sync.records)
        #expect(try await base.bindings() == [sync.binding])
        let note = try #require(sync.records.first { $0.content.title == "课程记录.md" })
        let plan = try #require(sync.records.first { $0.content.title == "Plan.json" })
        #expect(note.content.text == md)
        #expect(try await f.library.original(note.ref) == Data(md.utf8))
        #expect(try await f.library.original(plan.ref) == Data(json.utf8))
        let atlas = try await f.library.atlasItems()
        let parent = try #require(atlas.first { $0.title == "课程" })
        #expect(atlas.first { $0.id == note.id }?.parent == parent.id)
        #expect(atlas.first { $0.id == plan.id }?.parent == sync.binding.folder.object)
        #expect(try await f.library.timeSlice(TimeQuery(kind: "text")).map(\.ref).contains(note.ref))
        let both = note.content.fragments.filter { $0.quote == "先试两周" }
        try #require(both.count == 2)
        let quote = note.ref(both[1].id)
        let page = plan.ref(try #require(plan.content.fragments.first { $0.quote.contains("周三") }).id)
        let found = try await f.library.search("先试两周", as: .selection([quote])).map(\.ref)
        #expect(found == [quote])
        var selected = CollectionState()
        for pin in [page, quote, f.claim.ref] { selected.add(pin) }
        let collection = try await f.library.commit([
            .create(kind: "selection", content: selected.frozen(title: "Evidence"))
        ], reason: "synthetic collection")[0]
        let tools = try await ToolRegistry(library: f.library).open(inputs: selected.items,
                                                                   tools: ["lifeos_search", "lifeos_read"])
        let hit = try await call(tools, query: "先试")
        #expect(hit.references == [quote])
        #expect(try await call(tools, query: "隐藏邻行").references.isEmpty)
        let engine = ReviewEngine(library: f.library)
        let ticket = try await engine.prepare(inputs: selected.items)
        let review = try await engine.approve(ticket, read: true, draft: true, send: false)
        #expect(review.artifact.content.links == selected.items)
        #expect(!review.artifact.content.text.contains("隐藏邻行"))
        let archive = f.directory.appendingPathComponent("Synthetic.lifeos")
        try await f.library.export(to: archive)
        let restored = try await Library.restore(from: archive, to: f.directory.appendingPathComponent("restored.sqlite"))
        try await restored.rebuild()
        #expect(try await restored.check().issueCount == 0)
        #expect(try await restored.read(review.artifact.ref) == review.artifact)
        #expect(try await restored.original(note.ref) == Data(md.utf8))
        #expect(try await restored.excerpt(quote, as: .selection([quote])).text == "先试两周")
        #expect(try await CollectionState(restoring: restored.read(collection.ref).content).items == selected.items)
        let recoveredBase = KnowledgeBase(library: restored)
        #expect(try await recoveredBase.bindings() == [sync.binding])
        let binding = try await restored.read(sync.binding.ref)
        let payload = try #require(binding.content.payload)
        #expect(!String(decoding: payload, as: UTF8.self).contains(root.path))
        #expect(!binding.content.text.contains(root.path))
        #expect(await restored.resolve(binding.ref, as: .selection([binding.ref])) == .unavailable)
        let forkURL = f.directory.appendingPathComponent("fork.sqlite")
        let fork = try await Library.compose(from: [archive], to: forkURL)
        let forked = try #require(try await KnowledgeBase(library: fork).bindings().first)
        #expect(forked.ref.library == fork.id)
        #expect(forked.folder.library == fork.id)
        #expect(forked.count == sync.binding.count)
        let forkPreview = try await KnowledgeBase(library: fork).preview(directory: root, name: "教学资料", updating: forked.ref)
        #expect(forkPreview.items.map(\.state).contains(.changed))
    }

    @Test func explicitChangesPreserveHistoricalEvidenceAndNeverAutoDelete() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let root = try directory(f.directory, "Checkout")
        let base = KnowledgeBase(library: f.library)
        let id = UUID()
        let first = """
        {"lifeosID":"\(id)","rows":[{"id":"x","day":"周三"},{"id":"y","day":"周六"}]}
        """
        let second = """
        {"lifeosID":"\(id)","rows":[{"id":"y","day":"周六"},{"id":"x","day":"周五"}]}
        """
        try save(first, to: root, as: "Plan.json")
        try save("Old", to: root, as: "Retained.md")
        let initial = try await base.preview(directory: root, name: "Library")
        let original = try await base.commit(initial, selected: initial.suggested)
        let plan = try #require(original.records.first { $0.content.title == "Plan.json" })
        let old = try #require(plan.content.fragments.first { $0.quote.contains("周三") })
        let unchanged = try await base.preview(directory: root, name: "Library", updating: original.binding.ref)
        #expect(unchanged.suggested.isEmpty)
        #expect(unchanged.items.allSatisfy { $0.state == .unchanged && !$0.selectable })
        try FileManager.default.removeItem(at: root.appendingPathComponent("Plan.json"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("Retained.md"))
        try save(second, to: root, as: "Renamed.json")
        try save("New", to: root, as: "Today.md")
        let latest = try await base.preview(directory: root, name: "Library", updating: original.binding.ref)
        let change = try #require(latest.items.first { $0.state == .changed })
        #expect(change.previous == plan.ref)
        #expect(change.match == .declaredID)
        #expect(!latest.suggested.contains(change.id))
        #expect(latest.items.contains { $0.state == .missing && !$0.selectable })
        #expect(latest.suggested.count == 1)
        let committed = try await base.commit(latest, selected: latest.suggested.union([change.id]))
        let revised = try #require(committed.records.first { $0.id == plan.id })
        #expect(revised.previous == plan.revision)
        #expect(revised.content.fragments.contains { $0.id == old.id && $0.quote.contains("周五") })
        #expect(try await f.library.read(plan.ref(old.id)) == plan)
        #expect(try await f.library.original(plan.ref) == Data(first.utf8))
        #expect(try await f.library.original(revised.ref) == Data(second.utf8))
        #expect(try await f.library.history(plan.ref).count == 2)
        #expect(committed.binding.count == 3)
        #expect(try await f.library.atlasItems().contains { $0.title == "Retained.md" })
        let reopened = KnowledgeBase(library: try Library(at: f.directory.appendingPathComponent("library.sqlite")))
        #expect(try await reopened.bindings() == [committed.binding])
        let fresh = try await reopened.preview(directory: root, name: "Library", updating: committed.binding.ref)
        #expect(fresh.items.filter { $0.state == .unchanged }.count == 2)
        try await reopened.detach(committed.binding.ref)
        #expect(try await base.bindings().isEmpty)
        #expect(try await f.library.read(plan.ref(old.id)) == plan)
        await #expect(throws: KnowledgeError.stalePreview) {
            try await base.preview(directory: root, name: "Library", updating: committed.binding.ref)
        }
    }

    @Test func conflictsAreNotWidenedAndStaleWritesRollBack() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let root = try directory(f.directory, "Notes")
        let base = KnowledgeBase(library: f.library)
        try save("# Before", to: root, as: "X.md")
        let initial = try await base.preview(directory: root, name: "Notes")
        let clone = KnowledgeBase(library: try Library(at: f.directory.appendingPathComponent("library.sqlite")))
        await #expect(throws: KnowledgeError.stalePreview) {
            try await clone.commit(initial, selected: initial.suggested)
        }
        let saved = try await base.commit(initial, selected: initial.suggested)
        try save("# Changed", to: root, as: "X.md")
        try save("# Also new", to: root, as: "Z.md")
        let pending = try await base.preview(directory: root, name: "Notes", updating: saved.binding.ref)
        #expect(pending.items.first { $0.path == "X.md" }?.match == .pathCandidate)
        var content = saved.records[0].content
        content.fields["memory"] = "quarantined"
        let withdrawn = try await f.library.commit([
            .revise(base: saved.records[0].ref, content: content)
        ], reason: "synthetic quarantine")[0]
        let items = Set(pending.items.map(\.id))
        await #expect(throws: LibraryError.conflict) { try await base.commit(pending, selected: items) }
        #expect(try await f.library.search("Also new").isEmpty)
        let checked = try await base.preview(directory: root, name: "Notes", updating: saved.binding.ref)
        let conflict = try #require(checked.items.first { $0.state == .conflict })
        #expect(!conflict.selectable && conflict.previous == withdrawn.ref)
        await #expect(throws: KnowledgeError.noSelection) {
            try await base.commit(checked, selected: [conflict.id])
        }
        checked.revoke()
        await #expect(throws: ReviewError.revoked) { try await base.commit(checked, selected: checked.suggested) }
        try await base.detach(saved.binding.ref)
        await #expect(throws: LibraryError.conflict) { try await base.commit(pending, selected: pending.suggested) }
        #expect(try await f.library.search("Also new").isEmpty)
    }

    @Test func malformedInputsDuplicatesAndRestrictedSpace() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let base = KnowledgeBase(library: f.library)
        let root = try directory(f.directory, "Raw")
        try save("duplicate", to: root, as: "a.md")
        try save("duplicate", to: root, as: "b.md")
        try save(#"{"id":"first","id":"second"}"#, to: root, as: "c.json")
        try save(#"{"lifeosID":"this is not a UUID"}"#, to: root, as: "d.json")
        let sameID = UUID()
        try save("---\nlifeosID: \(sameID)\n---\nA", to: root, as: "e.md")
        try save("---\nlifeosID: \(sameID)\n---\nB", to: root, as: "f.md")
        let preview = try await base.preview(directory: root, name: "Private", space: .restricted)
        #expect(preview.suggested.count == 1)
        #expect(preview.items.filter { $0.state == .duplicate }.count == 1)
        #expect(preview.items.filter { $0.state == .conflict }.count == 4)
        let committed = try await base.commit(preview, selected: Set(preview.items.filter(\.selectable).map(\.id)))
        #expect(committed.records.count == 2)
        #expect(committed.records[0].id != committed.records[1].id)
        let pins = committed.records.map(\.ref)
        #expect(try await f.library.search("duplicate", as: .selection(pins)).isEmpty)
        let scope = try await ToolRegistry(library: f.library).open(inputs: pins, tools: ["lifeos_search"])
        #expect(try await call(scope, query: "duplicate").references.isEmpty)
    }

    @Test func directoryRejectsSymlinksHardLinksAndOversizedSources() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let base = KnowledgeBase(library: f.library)
        let root = try directory(f.directory, "Input")
        let outside = try directory(f.directory, "Outside")
        let target = outside.appendingPathComponent("Outside.md")
        try save("Never read", to: outside, as: "Outside.md")
        let alias = root.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
        await #expect(throws: KnowledgeError.invalidSource) { try await base.preview(directory: root, name: "Link") }
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.linkItem(at: target, to: root.appendingPathComponent("copy.md"))
        await #expect(throws: KnowledgeError.invalidSource) { try await base.preview(directory: root, name: "Link") }
        try FileManager.default.removeItem(at: root.appendingPathComponent("copy.md"))
        try Data(repeating: 65, count: 1_048_577).write(to: root.appendingPathComponent("Large.md"))
        await #expect(throws: KnowledgeError.limit) { try await base.preview(directory: root, name: "Link") }
        #expect(try await base.bindings().isEmpty)
    }
}

private actor GitHubFixture {
    enum Variation: Sendable {
        case success, truncated, mismatch, symlink, invalidPath, invalidBlob, oversized, duplicate, unicodeDirectories
    }
    let variation: Variation
    private(set) var calls = [String]()
    private(set) var approvals = 0
    private let commit = String(repeating: "a", count: 40)
    private let tree = String(repeating: "b", count: 40)
    private let blob = String(repeating: "c", count: 40)

    init(_ variation: Variation = .success) { self.variation = variation }

    func authorize(max: Int) throws {
        guard approvals < max else { throw KnowledgeError.unavailable }
        approvals += 1
    }

    func get(_ url: URL, limit: Int, authorize: ModelAuthorization) async throws -> Data {
        try await authorize()
        calls.append(url.absoluteString)
        let data = Data("# Synthetic\nApproved snippet\n".utf8)
        let object: [String: Any]
        let root = "https://api.github.com/repos/fixture/study/"
        switch url.absoluteString {
        case root + "commits/review", root + "commits/codex%2Freview":
            object = ["sha": commit, "commit": ["tree": ["sha": tree]]]
        case root + "git/trees/" + tree + "?recursive=1":
            let entry: [String: Any] = [
                "path": variation == .invalidPath ? "Docs/../other.md" : "Docs/Topic.md",
                "mode": variation == .symlink ? "120000" : "100644", "type": "blob", "sha": blob,
                "size": variation == .oversized ? 1_048_577 : data.count
            ]
            var nodes: [[String: Any]] = [
                ["path": "Other/NotSelected.md", "mode": "100644", "type": "blob", "sha": blob, "size": data.count],
                ["path": "Docs/.hidden.json", "mode": "100644", "type": "blob", "sha": blob, "size": data.count],
                entry
            ]
            if variation == .duplicate { nodes.append(entry) }
            if variation == .unicodeDirectories {
                nodes.append(["path": "Caf\u{e9}/Topic.md", "mode": "100644", "type": "blob",
                              "sha": blob, "size": data.count])
                nodes.append(["path": "Caf\u{e9}/.\u{301}hidden.md", "mode": "100644", "type": "blob",
                              "sha": String(repeating: "e", count: 40), "size": data.count])
                nodes.append(["path": "Cafe\u{301}/Other.md", "mode": "100644", "type": "blob",
                              "sha": String(repeating: "d", count: 40), "size": data.count])
            }
            object = ["sha": variation == .mismatch ? blob : tree, "truncated": variation == .truncated, "tree": nodes]
        case root + "git/blobs/" + blob:
            object = ["sha": blob, "size": data.count, "encoding": "base64",
                      "content": variation == .invalidBlob ? "wrong" : data.base64EncodedString() + "\n"]
        default: throw KnowledgeError.invalidRepositoryResponse
        }
        let response = try JSONSerialization.data(withJSONObject: object)
        guard response.count <= limit else { throw KnowledgeError.limit }
        return response
    }
}

extension ToolboxKnowledgeTests {
    @Test func githubScopesSubdirectoriesByExactUTF8Bytes() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let approved = try GitHubSource(owner: "fixture", repository: "study", ref: "review", subdirectory: "Caf\u{e9}")
        let distinct = try GitHubSource(owner: "fixture", repository: "study", ref: "review", subdirectory: "Cafe\u{301}")
        #expect(approved != distinct)
        let fixture = GitHubFixture(.unicodeDirectories)
        let kb = KnowledgeBase(library: f.library) { try await fixture.get($0, limit: $1, authorize: $2) }
        let preview = try await kb.preview(github: approved, name: "GitHub", authorize: {})
        #expect(preview.items.map(\.path) == ["Topic.md"])
        let saved = try await kb.commit(preview, selected: preview.suggested)
        await #expect(throws: KnowledgeError.conflict) {
            try await kb.preview(github: distinct, name: "GitHub", updating: saved.binding.ref, authorize: {})
        }
        #expect(await fixture.calls.count == 3)
    }

    @Test func publicGitHubProtocolPinsCommitAndNeedsFreshAuthorization() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let source = try GitHubSource(owner: "fixture", repository: "study", ref: "codex/review", subdirectory: "Docs")
        let fixture = GitHubFixture()
        let kb = KnowledgeBase(library: f.library) { try await fixture.get($0, limit: $1, authorize: $2) }
        let preview = try await kb.preview(github: source, name: "GitHub") { try await fixture.authorize(max: 4) }
        let calls = await fixture.calls
        try #require(calls.count == 3)
        #expect(calls[0].hasSuffix("/commits/codex%2Freview"))
        #expect(calls.allSatisfy { $0.hasPrefix("https://api.github.com/repos/fixture/study/") })
        #expect(calls[1].hasSuffix("?recursive=1"))
        #expect(!calls.joined().contains("Topic.md"))
        #expect(preview.items.map(\.path) == ["Topic.md"])
        #expect(preview.commitSHA == String(repeating: "a", count: 40))
        #expect(preview.skipped == 2)
        #expect(try await kb.bindings().isEmpty)
        let result = try await kb.commit(preview, selected: preview.suggested)
        #expect(result.binding.github == source)
        #expect(result.records[0].content.fields["knowledge.commit"] == preview.commitSHA)
        #expect(try await f.library.original(result.records[0].ref) == Data("# Synthetic\nApproved snippet\n".utf8))
        let different = try GitHubSource(owner: "elsewhere", repository: "study", ref: "review")
        await #expect(throws: KnowledgeError.conflict) {
            try await kb.preview(github: different, name: "GitHub", updating: result.binding.ref, authorize: {})
        }
        let denied = GitHubFixture()
        let next = KnowledgeBase(library: f.library) { try await denied.get($0, limit: $1, authorize: $2) }
        await #expect(throws: KnowledgeError.unavailable) {
            try await next.preview(github: source, name: "GitHub", updating: result.binding.ref) {
                try await denied.authorize(max: 1)
            }
        }
        #expect(await denied.calls.count == 1)
        #expect(try await next.bindings() == [result.binding])
    }

    @Test func wrongRepositoryIdentityOrEscapingPathsCannotProduceASelection() async throws {
        for invalid in ["", ".", "..", "x//y", "x/", "/x", "x/../Y", "1/2/3/4/5/6/7/8/9", "x?token=bad", "a%2Fb", "", "x y", "x\\a"] {
            #expect(throws: KnowledgeError.invalidSource) {
                try GitHubSource(owner: "fixture", repository: "study", ref: invalid)
            }
        }
        #expect(throws: KnowledgeError.invalidSource) {
            try GitHubSource(owner: "bad@example", repository: "study", ref: "main")
        }
        #expect(throws: KnowledgeError.invalidSource) {
            try GitHubSource(owner: "fixture", repository: "study", ref: "main", subdirectory: "../elsewhere")
        }
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let source = try GitHubSource(owner: "fixture", repository: "study", ref: "review", subdirectory: "Docs")
        for variation: GitHubFixture.Variation in [.truncated, .mismatch, .symlink, .invalidPath, .invalidBlob, .oversized, .duplicate] {
            let fixture = GitHubFixture(variation)
            let kb = KnowledgeBase(library: f.library) { try await fixture.get($0, limit: $1, authorize: $2) }
            await #expect(throws: KnowledgeError.self) {
                try await kb.preview(github: source, name: "Test", authorize: {})
            }
            #expect(try await kb.bindings().isEmpty)
        }
    }
}

extension ToolboxKnowledgeTests {
    @Test func detachingDuringReadStopsSubsequentGitHubRequests() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let source = try GitHubSource(owner: "fixture", repository: "study", ref: "review", subdirectory: "Docs")
        let fixture = GitHubFixture()
        let owner = KnowledgeBase(library: f.library) { try await fixture.get($0, limit: $1, authorize: $2) }
        let initial = try await owner.preview(github: source, name: "Course", authorize: {})
        let saved = try await owner.commit(initial, selected: initial.suggested)
        let refreshing = GitHubFixture()
        let other = KnowledgeBase(library: f.library) { url, budget, authorize in
            let response = try await refreshing.get(url, limit: budget, authorize: authorize)
            if await refreshing.calls.count == 1 { try await owner.detach(saved.binding.ref) }
            return response
        }
        await #expect(throws: KnowledgeError.stalePreview) {
            try await other.preview(github: source, name: "Course", updating: saved.binding.ref, authorize: {})
        }
        #expect(await refreshing.calls.count == 1)
        #expect(try await owner.bindings().isEmpty)
        #expect(try await f.library.read(saved.records[0].ref) == saved.records[0])
    }
}
