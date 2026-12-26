import Foundation
import LifeCore
import Testing
@testable import LifeWorkspace

@Suite("Finder folder import")
struct FolderImportTests {
    private func fresh() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    @Test func stagedFilesKeepHierarchyAndTimestampsAcrossRetriesAndRecovery() async throws {
        let root = try fresh()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Library(at: root.appendingPathComponent("db.sqlite"))
        let album = root.appendingPathComponent("课程", isDirectory: true)
        for name in ["空目录", "第一周", "第二周"] {
            let dir = album.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if name == "空目录" { continue }
            try Data("same bytes".utf8).write(to: dir.appendingPathComponent("笔记.md"))
            try Data([1, 2, 3, 4]).write(to: dir.appendingPathComponent("Class.wav"))
            let transcript = "1\n00:01:15,000 --> 00:01:20,000\n\(name)"
            try Data(transcript.utf8).write(to: dir.appendingPathComponent("Class.srt"))
        }
        try Data("secret".utf8).write(to: album.appendingPathComponent(".private"))
        let parent = try await library.createFolder(title: "Studies")
        let batch = try await ImportBatch.stage(urls: [album], in: library, copy: nil, under: parent.ref)
        #expect(batch.skippedHidden == 1)
        #expect(batch.items.count == 10)
        #expect(batch.initialSelection.count == 10)
        #expect(batch.items.filter(\.duplicate).count == 2)
        #expect(try await library.list().count == 1)
        let old = album.appendingPathComponent("第一周/笔记.md")
        try Data("changed on disk".utf8).write(to: old)
        let selected = batch.initialSelection
        let inserted = try await batch.commit(selected: selected, space: .study, to: library)
        #expect(inserted.count == 10)
        #expect(try await batch.commit(selected: selected, space: .study, to: library) == inserted)
        let items = try await library.atlasItems()
        #expect(items.count == 11)
        let top = try #require(items.first { $0.title == "课程" })
        #expect(top.parent == parent.id)
        #expect(try await library.search("secret").isEmpty)
        #expect(items.filter { $0.title == "笔记.md" }.count == 2)
        for item in items where item.kind == "folder" && item.id != parent.id && item.id != top.id {
            let children = items.filter { $0.parent == item.id }
            if item.title == "空目录" {
                #expect(children.isEmpty)
            } else {
                #expect(children.count == 3)
                let audio = try #require(children.first { $0.kind == "audio" })
                let audioPin = try await library.read(audio.ref)
                #expect(audioPin.content.fragments.first?.quote == item.title)
                #expect(audioPin.content.occurredMS == nil)
                #expect(audioPin.content.fields["file.modifiedMS"]?.isEmpty == false)
                let note = try #require(children.first { $0.title == "笔记.md" })
                #expect(try await library.original(note.ref) == Data("same bytes".utf8))
            }
        }
        #expect(!inserted.contains { $0.content.title.contains(root.path) })
        let package = root.appendingPathComponent("Package")
        try await library.export(to: package)
        let copy = try await Library.restore(from: package, to: root.appendingPathComponent("restored"))
        try await copy.rebuild()
        #expect(try await copy.atlasItems() == items)
        #expect(try await copy.check().issueCount == 0)
    }

    @Test func excludingBranchOrCaptionsNeverImportsDeselectedBytes() async throws {
        let root = try fresh()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Library(at: root.appendingPathComponent("db"))
        let album = root.appendingPathComponent("Parent")
        let nested = album.appendingPathComponent("Child")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let media = nested.appendingPathComponent("audio.wav")
        let sidecar = nested.appendingPathComponent("audio.srt")
        try Data([1]).write(to: media)
        try Data("1\n00:01:15,000 --> 00:01:20,000\ncaption secret".utf8).write(to: sidecar)
        let batch = try await ImportBatch.stage(urls: [album], in: library, copy: nil)
        let parent = try #require(batch.items.first)
        let sub = try #require(batch.items.first { $0.content.title == "Child" })
        let clip = try #require(batch.items.first { $0.kind == "audio" })
        let captions = try #require(batch.items.first { $0.kind == "text" })
        #expect(clip.content.fragments.count == 1)
        let empty = batch.toggling(parent, on: false, selection: batch.initialSelection)
        #expect(empty.isEmpty)
        let branch = batch.toggling(sub, on: true, selection: empty)
        #expect(branch == batch.initialSelection)
        let one = batch.toggling(clip, on: true, selection: empty)
        #expect(one == Set([parent.id, sub.id, clip.id]))
        #expect(one == batch.toggling(captions, on: false, selection: branch))
        await #expect(throws: LibraryError.invalidCommand) {
            try await batch.commit(selected: [clip.id], space: .personal, to: library)
        }
        let result = try await batch.commit(selected: one, space: .personal, to: library)
        let saved = try #require(result.first { $0.kind == "audio" })
        #expect(saved.content.text.isEmpty)
        #expect(saved.content.payload == nil)
        #expect(saved.content.fragments.isEmpty)
        #expect(try await library.search("caption secret").isEmpty)
        #expect(try await library.check().originals == 1)
        await #expect(throws: LibraryError.repeatedRequest) {
            try await batch.commit(selected: branch, space: .personal, to: library)
        }
    }

    @Test func staleDestinationRollsBackRecordsAndBytes() async throws {
        let root = try fresh()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Library(at: root.appendingPathComponent("db"))
        let file = root.appendingPathComponent("new.txt")
        try Data("no partial".utf8).write(to: file)
        let folder = try await library.createFolder(title: "Target")
        let batch = try await ImportBatch.stage(urls: [file], in: library, copy: nil, under: folder.ref)
        try await library.renameFolder(folder.ref, to: "Renamed")
        await #expect(throws: LibraryError.conflict) {
            try await batch.commit(selected: batch.initialSelection, space: .study, to: library)
        }
        #expect(try await library.atlasItems().count == 1)
        #expect(try await library.check().originals == 0)
    }

    @Test func rejectsNestedSymlinksOverlappingRootsAndOversizeInventory() async throws {
        let root = try fresh()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        let source = root.appendingPathComponent("Input", isDirectory: true)
        let other = root.appendingPathComponent("Outside")
        try manager.createDirectory(at: source, withIntermediateDirectories: false)
        try Data("outside".utf8).write(to: other)
        let link = source.appendingPathComponent("link")
        try manager.createSymbolicLink(at: link, withDestinationURL: other)
        await #expect(throws: (any Error).self) {
            try await ImportBatch.stage(urls: [source], in: nil, copy: nil)
        }
        try manager.removeItem(at: link)
        let entry = source.appendingPathComponent("entry.dat")
        try Data().write(to: entry)
        await #expect(throws: (any Error).self) {
            try await ImportBatch.stage(urls: [source, entry], in: nil, copy: nil)
        }
        for n in 1..<FileAccess.entryLimit {
            try Data().write(to: source.appendingPathComponent("f\(n).txt"))
        }
        await #expect(throws: (any Error).self) {
            try await ImportBatch.stage(urls: [source], in: nil, copy: nil)
        }
    }
}
