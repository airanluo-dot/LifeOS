import Foundation
import LifeAgent
import LifeCore
import LifeExtensions

enum Check: String, Error {
    case usage, directory, sample, preview, selection, scope, projection, citations, receipts, archive
}

/// 只批准随示例发布的三个合成文件。权限和测试预期均由受信宿主指定。
struct Sample {
    let manifest: Data
    let article: Data
    let tool: Data
    let module = "org.example.fieldnotes"
    let kind = "org.example.fieldnotes.transect"
    let toolID = "org_example_fieldnotes_visits"
    let title = "蓝花圃北线 · 五月样方（合成）"
    let dawn = "06:13 [访花] 蜂类停在蓝花上。"
    let dusk = "17:31 [访花] 蜂类接触花药。\n17:34 [掠过] 蝴蝶未停留。\n17:36 [访花] 蝇类停在花心。"
    let limits = "阵风遮挡两分钟，不能据此推断全天访花频率。"

    static func readFile(_ url: URL, limit: Int) throws -> Data {
        let info = try FileManager.default.attributesOfItem(atPath: url.path)
        guard info[.type] as? FileAttributeType == .typeRegular,
              let bytes = info[.size] as? NSNumber, bytes.int64Value <= Int64(limit)
        else { throw Check.sample }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: bytes.intValue + 1), data.count == bytes.int64Value
        else { throw Check.sample }
        return data
    }

    init() throws {
        let root = URL(fileURLWithPath: "Examples", isDirectory: true)
        func load(_ file: String, _ expected: String) throws -> Data {
            let data = try Sample.readFile(root.appendingPathComponent(file), limit: 1024)
            guard digest(data) == expected else { throw Check.sample }
            return data
        }
        manifest = try load("Extensions/FieldNotes/manifest.json", "d2b0eef9f879186a992d65f7b2c88bab73866adbf77d77031a3a408ccca83f3d")
        article = try load("Extensions/FieldNotes/article.json", "928309e33c9bc04563aad5d541ed7029aa42d0847cb0779718705e7fccb2ef8b")
        tool = try load("Toolbox/FieldNotes/tool.json", "464d9517833d048b549f9e5865fcd7099f467edd63bf3efbe14ca3030c94e5ee")
    }

    func importSample(in library: Library) async throws -> [Reference] {
        let catalog = ExtensionCatalog()
        try await catalog.install(manifest, approving: [
            .importDocument, .render, .exportOriginal, .readSelection, .observeChanges
        ])
        let preview = try await catalog.prepareImport(article, module: module, space: .study, in: library)
        guard preview.content.title == title,
              preview.content.text == [dawn, dusk, limits].joined(separator: "\u{2029}"),
              preview.content.original == digest(article), preview.content.links.isEmpty
        else { throw Check.preview }
        let record = try await catalog.commit(preview, to: library)
        let card = await catalog.render(record)
        guard !card.isFallback, record.kind == kind,
              card.rows.map(\.value) == [dawn, dusk, limits]
        else { throw Check.projection }

        // 从只获准搜索傍晚段的会话收集命中，再按卡片的晨间固定链接返回。
        let evening = card.rows[1].ref
        var inputs = [try await searchEvening(evening, in: library)]
        let morning = try Reference(url: card.rows[0].ref.url)
        guard morning == card.rows[0].ref, morning != evening,
              morning.object == evening.object, morning.revision == evening.revision
        else { throw Check.selection }
        inputs.append(morning)
        let excerpt = try await catalog.invoke(module: module, reference: evening,
                                               approved: [evening], in: library)
        guard excerpt.text == dusk, excerpt.ref == evening else { throw Check.projection }
        do {
            _ = try await catalog.invoke(module: module, reference: morning, approved: [evening], in: library)
            throw Check.scope
        } catch ModuleError.denied {}
        try await catalog.uninstall(module)
        guard await catalog.render(record).isFallback else { throw Check.projection }
        return inputs
    }

    private func searchEvening(_ pin: Reference, in library: Library) async throws -> Reference {
        struct Reply: Decodable {
            struct Result: Decodable {
                struct Content: Decodable {
                    struct Hit: Decodable { let ref: URL; let text: String? }
                    let items: [Hit]
                }
                let structuredContent: Content
            }
            let result: Result
        }
        let session = try ScopedToolSession(library: library, inputs: [pin], tools: [.search],
                                            maxCalls: 4, maxBytes: 65_536, validFor: 60)
        do {
            var found: Reference?
            for (index, query) in ["访花", "06:13", "阵风", "SYN-LANTERN-17"].enumerated() {
                let frame = try JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0", "method": "tools/call", "id": index + 1,
                    "params": [
                        "name": "lifeos_search", "arguments": ["query": query],
                        "_meta": ["io.modelcontextprotocol/protocolVersion": "2026-07-28",
                                  "io.modelcontextprotocol/clientCapabilities": [:]]
                    ]
                ])
                guard let data = await session.handle(frame) else { throw Check.projection }
                let hits = try JSONDecoder().decode(Reply.self, from: data).result.structuredContent.items
                if index == 0 {
                    guard hits.count == 1, let hit = hits.first, hit.text == nil else { throw Check.projection }
                    found = try Reference(url: hit.ref)
                } else if !hits.isEmpty {
                    throw Check.scope
                }
            }
            guard let found, found == pin else { throw Check.selection }
            await session.revoke()
            return found
        } catch {
            await session.revoke()
            throw error
        }
    }
}
