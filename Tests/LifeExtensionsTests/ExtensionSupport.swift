import Foundation
import LifeCore
import LifeExtensions

struct ReadingFixture {
    static var sample: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Examples/Extensions/Reading", isDirectory: true)
    }

    let definition: Data
    let document: Data
    let manifest: ModuleManifest
    let folder: URL
    let library: Library
    let catalog: ExtensionCatalog

    init(source: URL = ReadingFixture.sample) throws {
        definition = try Data(contentsOf: source.appendingPathComponent("manifest.json"))
        document = try Data(contentsOf: source.appendingPathComponent("article.json"))
        manifest = try ModuleManifest.decode(definition)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        library = try Library(at: folder.appendingPathComponent("test.sqlite"))
        catalog = try ExtensionCatalog(at: folder.appendingPathComponent("catalog.json"))
    }

    func close() { try? FileManager.default.removeItem(at: folder) }

    func install() async throws {
        try await catalog.install(definition, approving: manifest.capabilities)
    }

    func create(space: Space = .study, links: [Reference] = []) async throws -> Record {
        let preview = try await catalog.prepareImport(document, module: manifest.id, space: space, links: links, in: library)
        return try await catalog.commit(preview, to: library)
    }

    func revised(_ mutations: (inout [String: Any]) -> Void) throws -> Data {
        var object = try JSONSerialization.jsonObject(with: definition) as? [String: Any] ?? [:]
        mutations(&object)
        return try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
    }
}
