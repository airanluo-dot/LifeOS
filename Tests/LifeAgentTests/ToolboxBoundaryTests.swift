import Foundation
import LifeCore
import Testing
@testable import LifeAgent

@Suite("Atomic tool result checks and repository lifetimes")
struct ToolboxBoundaryTests {
    private func search(_ scoped: ScopedToolSession, id: Int) async throws -> Data {
        let frame = Data("""
        {"jsonrpc":"2.0","id":\(id),"method":"tools/call","params":{
        "_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28",
        "io.modelcontextprotocol/clientCapabilities":{}},
        "name":"lifeos_search","arguments":{"query":"synthetic"}}}
        """.utf8)
        return try #require(await scoped.handle(frame))
    }

    @Test func searchRevalidatesCatalogAndVisiblePinsTogether() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Snapshot-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Library.sqlite")
        let library = try Library(at: file)
        let rows = try await library.commit([
            .create(kind: "note", content: Content(title: "First", text: "synthetic alpha")),
            .create(kind: "note", content: Content(title: "Second", text: "synthetic beta")),
            .create(kind: "note", space: .restricted, content: Content(title: "Private", text: "synthetic hidden"))
        ], reason: "fixture")
        let writer = try Library(at: file)
        let registry = ToolRegistry(library: writer)
        func channel(_ snapshot: CommitConstraints) throws -> ScopedToolSession {
            try ScopedToolSession(library: library, inputs: rows.map(\.ref), tools: [.read, .search],
                                  extensions: [], maxCalls: 8, maxBytes: 65_536,
                                  validFor: 60, catalog: snapshot)
        }
        // Exercise the final read check in isolation, without ToolSession's
        // additional checks around each RPC.
        let initial = try channel(CommitConstraints(absent: [registry.catalogRef.object]))
        let good = String(decoding: try await search(initial, id: 1), as: UTF8.self)
        #expect(good.contains("synthetic alpha") && good.contains("synthetic beta"))
        #expect(!good.contains("synthetic hidden"))
        try await registry.disable("lifeos_locate")
        let absent = String(decoding: try await search(initial, id: 2), as: UTF8.self)
        #expect(absent.contains("1001") && !absent.contains("synthetic"))

        let baseline = try #require(try await registry.checkpoint())
        let reviewed = try channel(CommitConstraints(current: [baseline]))
        var quarantine = rows[1].content
        quarantine.fields["memory"] = "quarantined"
        try await writer.commit([.revise(base: rows[1].ref, content: quarantine)], reason: "withdraw")
        let visible = String(decoding: try await search(reviewed, id: 1), as: UTF8.self)
        #expect(visible.contains("synthetic alpha"))
        #expect(!visible.contains("synthetic beta") && !visible.contains("synthetic hidden"))
        try await registry.enable("lifeos_locate", approving: [.locateSelection])
        let replaced = String(decoding: try await search(reviewed, id: 2), as: UTF8.self)
        #expect(replaced.contains("1001") && !replaced.contains("synthetic"))
    }

    @Test func closingDuringApprovalBlocksRepositoryDelivery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Repository-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Library(at: root.appendingPathComponent("Library.sqlite"))
        let synthetic = KnowledgeBase(library: library) { _, _, authorize in
            try await authorize()
            Issue.record("The suspended request must not reach transport")
            throw KnowledgeError.invalidRepositoryResponse
        }
        let repo = try GitHubSource(owner: "fixture", repository: "test", ref: "demo")
        await #expect(throws: ReviewError.revoked) {
            try await synthetic.preview(github: repo, name: "Synthetic") { synthetic.close() }
        }
        #expect(try await library.list().isEmpty)
    }
}
