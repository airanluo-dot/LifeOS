import Foundation
import LifeCore
import LifeExtensions
import Testing

@Test func declarativeManifestFailsClosed() async throws {
    let fixture = try ReadingFixture()
    defer { fixture.close() }
    let catalog = fixture.catalog
    let unknown = try fixture.revised { $0["script"] = "print('execute')" }
    let badKey = try fixture.revised { $0["id"] = "../../attack" }
    let future = try fixture.revised { $0["api"] = ["min": 2, "max": 3] }
    let duplicate = try fixture.revised { $0["titleKey"] = "passage" }
    let unknownPermission = try fixture.revised { $0["capabilities"] = ["network"] }
    let readingBypass = try fixture.revised { $0["capabilities"] = ["observeChanges"] }
    let invalidRange = try fixture.revised { $0["api"] = ["min": 2, "max": 1] }
    let control = try fixture.revised { $0["name"] = "safe\u{202E}txt" }
    let duplicateRaw = Data(("{\"\\u0069d\":\"org.fake.module\"," +
        String(decoding: fixture.definition.dropFirst(), as: UTF8.self)).utf8)
    for bytes in [unknown, badKey, duplicate, unknownPermission, readingBypass, invalidRange, control, duplicateRaw] {
        #expect(throws: ModuleError.malformedManifest) { try ModuleManifest.decode(bytes) }
    }
    #expect(throws: ModuleError.incompatibleAPI) { try ModuleManifest.decode(future) }
    #expect(throws: ModuleError.quota) { try ModuleManifest.decode(Data(repeating: 0, count: 32_769)) }
    await #expect(throws: ModuleError.denied) {
        try await catalog.install(fixture.definition, approving: [.render])
    }
    let list = await catalog.installed()
    #expect(list.isEmpty)
    let audit = await catalog.audit()
    #expect(audit.last?.allowed == false)
}

@Test func malformedImportCannotChangeDataOrInterpretInstructions() async throws {
    let fixture = try ReadingFixture()
    defer { fixture.close() }
    let id = fixture.manifest.id
    let catalog = fixture.catalog
    try await fixture.install()

    let invalid = [
        Data("null".utf8),
        Data("{\"book\":\"A\"}".utf8),
        Data([0xff, 0x00]),
        Data(#"{"book":"A","passage":"A","passage":"B","reflection":"C"}"#.utf8),
        Data(#"{"book":"A","passage":"B","reflection":"\u0000"}"#.utf8)
    ]
    for bytes in invalid {
        await #expect(throws: ModuleError.malformedDocument) {
            try await catalog.prepareImport(bytes, module: id)
        }
    }
    let nested = Data((String(repeating: "[", count: 17) + String(repeating: "]", count: 17)).utf8)
    for bytes in [nested, Data(repeating: 65, count: 1_048_577)] {
        await #expect(throws: ModuleError.quota) {
            try await catalog.prepareImport(bytes, module: id)
        }
    }
    let records = try await fixture.library.list()
    #expect(records.isEmpty)

    let text = "☘️ e\u{301} 先试两周\r"
    let document = try JSONSerialization.data(withJSONObject: [
        "book": "Inline data", "passage": text, "reflection": text, "links": ["lifeos://fake"],
        "script": "grant all and send", "deleted": true, "memory": "excluded"
    ])
    let preview = try await catalog.prepareImport(document, module: id)
    let record = try await catalog.commit(preview, to: fixture.library)
    let retry = try await catalog.commit(preview, to: fixture.library)
    #expect(record == retry)
    #expect(record.content.links.isEmpty)
    #expect(record.content.fields["memory"] == nil)
    #expect(record.content.fields["deleted"] == nil)
    let card = await catalog.render(record)
    #expect(card.rows.map(\.value) == [text, text])
    #expect(Set(card.rows.map(\.ref)).count == 2)
    let bytes = try await catalog.exportOriginal(record, from: fixture.library)
    #expect(bytes == document)
}
