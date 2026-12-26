import Foundation
import Testing
import LifeCore

@Test func opensThePublishedLinuxEncryptedFixtureUsingPlatformPrimitives() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Examples")
    let encrypted = root.appendingPathComponent("Study-backup-v1.bin")
    let archive = root.appendingPathComponent("Study.lifeos")
    let password = "LifeOS synthetic fixture 01"
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: scratch) }
    #expect(try Library.previewBackup(from: encrypted, password: password) == Library.preview(from: archive))
    let a = try await Library.restoreBackup(from: encrypted, password: password, to: scratch.appendingPathComponent("a"))
    let b = try await Library.restore(from: archive, to: scratch.appendingPathComponent("b"))
    let original = try await b.changes(after: 0, limit: 100).map(\.1)
    #expect(try await a.changes(after: 0, limit: 100).map(\.1) == original)
    for item in original where item.content.original != nil {
        let data = try await b.original(item.ref)
        #expect(try await a.original(item.ref) == data)
    }
    #expect(try await a.check().issueCount == 0)
}
