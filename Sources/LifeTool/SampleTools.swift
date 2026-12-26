import Foundation
import LifeAgent
import LifeCore

/// A local integration harness. It never accepts a library location, token, tool declaration or grant over stdin.
func serveSyntheticLibrary() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LifeOS-Tools-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try Library(at: directory.appendingPathComponent("Example.sqlite"))
    let items = try await SampleLibrary.populate(store)
    let approved = [
        items[0].ref(items[0].content.fragments[1].id),
        items[1].ref(items[1].content.fragments[0].id),
        items[4].ref, items[5].ref, items[6].ref
    ]
    let session = try ScopedToolSession(library: store, inputs: approved)
    var frame = Data()
    let input = FileHandle.standardInput, output = FileHandle.standardOutput
    // Bounded serial stdio. A host using the actor directly can deliver cancellation concurrently.
    while true {
        let bytes = input.availableData
        if bytes.isEmpty { break }
        for byte in bytes {
            try Task.checkCancellation()
            if byte == 10 {
                if frame.last == 13 { frame.removeLast() }
                if let reply = await session.handle(frame) { try output.write(contentsOf: reply + Data([10])) }
                frame.removeAll(keepingCapacity: true)
            } else {
                guard frame.count < ScopedToolSession.maximumFrameBytes else {
                    await session.revoke()
                    throw LibraryError.tooLarge
                }
                frame.append(byte)
            }
        }
    }
    await session.revoke()
    guard frame.isEmpty else { throw LibraryError.malformed }
}
