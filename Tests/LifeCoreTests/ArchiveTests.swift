import Foundation
import Testing
@testable import LifeCore

@Suite("Long-term recovery")
struct ArchiveTests {
    @Test func completeHistoryAndReceiptReplay() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let sample = try await SampleLibrary.populate(f.db)
        let audio = sample[0]
        let old = audio.ref(audio.content.fragments[1].id)
        var revised = audio.content
        revised.fragments.reverse()
        revised.fields["memory"] = "excluded"
        revised.payload = Data([0xAA, 0x01])
        let request = UUID()
        let command: [Change] = [.revise(base: audio.ref, content: revised)]
        let updated = try await f.db.commit(command, reason: "edit", request: request)
        let folder = f.dir.appendingPathComponent("archive")
        try await f.db.export(to: folder)
        let summary = try Library.preview(from: folder)
        #expect(summary.files == 2)
        #expect(summary.versions == 8)
        let copy = try await Library.restore(from: folder, to: f.dir.appendingPathComponent("new.sqlite"))
        #expect(copy.id == f.db.id)
        try await copy.rebuild()
        #expect(try await copy.commit(command, reason: "edit", request: request) == updated)
        #expect(await copy.resolve(old, as: .selection([old])) == .unavailable)
        let source = try await f.db.changes(after: 0, limit: 100)
        let restored = try await copy.changes(after: 0, limit: 100)
        #expect(source.map(\.0) == restored.map(\.0))
        #expect(source.map(\.1) == restored.map(\.1))
        #expect(try await copy.history(old) == [updated[0], audio])
        for item in sample where item.content.original != nil {
            let before = try await f.db.original(item.ref)
            #expect(try await copy.original(item.ref) == before)
        }
        let forward = try await copy.neighbors(sample[4].ref)
        #expect(Set(forward.map(\.ref)) == Set([sample[5].ref, sample[6].ref]))
        #expect(try await copy.neighbors(old) == [sample[5]])
        await #expect(throws: LibraryError.destinationExists) { try await Library.restore(from: folder, to: f.file) }
        await #expect(throws: LibraryError.destinationExists) { try await copy.export(to: folder) }
    }

    @Test func corruptionDoesNotPublishLibrary() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let sample = try await SampleLibrary.populate(f.db)
        let folder = f.dir.appendingPathComponent("archive")
        try await f.db.export(to: folder)
        let hash = try #require(sample[0].content.original)
        let blob = folder.appendingPathComponent(hash + ".bin")
        let bytes = try Data(contentsOf: blob)
        let file = f.dir.appendingPathComponent("unpublished.sqlite")
        var altered = bytes
        altered[0] ^= 0x80
        try altered.write(to: blob)
        await #expect(throws: LibraryError.corrupt) { try await Library.restore(from: folder, to: file) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let elsewhere = f.dir.appendingPathComponent("unexpected.bin")
        try bytes.write(to: elsewhere)
        try FileManager.default.removeItem(at: blob)
        try FileManager.default.createSymbolicLink(at: blob, withDestinationURL: elsewhere)
        await #expect(throws: LibraryError.offline) { try await Library.restore(from: folder, to: file) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.removeItem(at: blob)
        try bytes.write(to: blob)
        let retry = try await Library.restore(from: folder, to: file)
        #expect(try await retry.original(sample[0].ref) == bytes)
    }

    @Test func partialExportDoesNotSilentlyIncludeSources() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let sample = try await SampleLibrary.populate(f.db)
        let relation = sample[5]
        let preview = try await f.db.previewExport(objects: [relation.id])
        #expect(preview.missingDependencies == Set([sample[0].id, sample[4].id]))
        let folder = f.dir.appendingPathComponent("archive")
        await #expect(throws: LibraryError.invalidLink) { try await f.db.export(to: folder, objects: [relation.id]) }
        try await f.db.export(to: folder, objects: [relation.id, sample[0].id, sample[4].id])
        let copy = try await Library.restore(from: folder, to: f.dir.appendingPathComponent("partial.sqlite"))
        #expect(try await copy.list().count == 3)
        #expect(try await copy.search("私人").isEmpty)
        #expect(await copy.resolve(sample[3].ref) == .unavailable)
        #expect(try await copy.neighbors(sample[4].ref) == [relation])
    }

    @Test func authenticatedBackupWrongPasswordTamperingAndMultiChunk() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let sample = try await SampleLibrary.populate(f.db)
        let many = Data(repeating: 11, count: 2_500_001)
        let item = try ImportItem(name: "payload.bin", data: many)
        let extra = try await f.db.commit([item.change], originals: [many], reason: "binary")[0]
        let backup = f.dir.appendingPathComponent("study.lifeosbackup")
        let phrase = "仅限合成测试 0123!"
        await #expect(throws: BackupError.passwordLength) { try await f.db.backup(to: backup, password: "short") }
        try await f.db.backup(to: backup, password: phrase)
        var encrypted = try Data(contentsOf: backup)
        #expect(encrypted.range(of: Data("先试两周".utf8)) == nil)
        #expect(try Library.previewBackup(from: backup, password: phrase).files == 3)
        #expect(throws: BackupError.invalidOrUnauthenticated) {
            try Library.previewBackup(from: backup, password: phrase + "?")
        }
        let copy = try await Library.restoreBackup(from: backup, password: phrase, to: f.dir.appendingPathComponent("new"))
        #expect(try await copy.original(extra.ref) == many)
        #expect(try await copy.read(sample[4].ref) == sample[4])
        encrypted[encrypted.count - 1] ^= 1
        try encrypted.write(to: backup)
        let failed = f.dir.appendingPathComponent("failed")
        await #expect(throws: BackupError.invalidOrUnauthenticated) {
            try await Library.restoreBackup(from: backup, password: phrase, to: failed)
        }
        #expect(!FileManager.default.fileExists(atPath: failed.path))
        try encrypted.dropLast(33).write(to: backup)
        #expect(throws: BackupError.invalidOrUnauthenticated) {
            try Library.previewBackup(from: backup, password: phrase)
        }
    }

    @Test func migrateV1AndRefuseFutureDatabase() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let sample = try await SampleLibrary.populate(f.db)
        let db = try Database(url: f.file)
        try db.script("DROP INDEX bySourceID; PRAGMA user_version=1;")
        // The second CREATE INDEX collides, so even the first CREATE must roll back.
        #expect(throws: StoreFailure.self) { try Library(at: f.file) }
        #expect(try db.scalar("PRAGMA user_version")?.int == 1)
        #expect(try db.scalar("SELECT 1 FROM sqlite_schema WHERE name='bySourceID'") == nil)
        try db.script("DROP INDEX byTargetID")
        let upgraded = try Library(at: f.file)
        #expect(try db.scalar("PRAGMA user_version")?.int == 3)
        #expect(try await upgraded.read(sample[0].ref) == sample[0])
        #expect(try await upgraded.neighbors(sample[4].ref).count == 2)
        try db.script("PRAGMA user_version=99")
        #expect(throws: LibraryError.unsupportedSchema) { try Library(at: f.file) }
        #expect(try db.scalar("PRAGMA user_version")?.int == 99)
    }
}
