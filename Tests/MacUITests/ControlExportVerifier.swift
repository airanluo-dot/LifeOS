import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Independent reader for the single native study scenario. The UI test target
/// does not import the app, the scheduler, its JSON codec or a library handle.
enum ControlExportVerifier {
    enum Failure: Error { case structure, scope, graph, receipt, output, citations }

    private struct Pin: Decodable, Hashable {
        let library, object, revision: UUID
        let fragment: UUID?
    }
    private struct Export: Decodable {
        let format: String
        let version: Int
        let agents: [Agent]
        let workflows: [Graph]
        let runs: [Run]
        let tools: [Tool]
        let artifacts: [Artifact]
    }
    private struct Agent: Decodable {
        let id: UUID
        let enabled: Bool
        let tools: [String]
        let memory: [Pin]
        let allowed: [Pin]?
        let environment: Environment
        let profile: Profile
        struct Environment: Decodable { let allowLoopback, allowRemote: Bool }
        struct Profile: Decodable { let endpoint, model, provider: String }
    }
    private struct Tool: Decodable { let manifest: String }
    private struct Manifest: Decodable { let id, operation: String }
    private struct Graph: Decodable {
        let id: UUID
        let nodes: [Node]
        let edges: [Edge]
        struct Node: Decodable {
            let id: UUID
            let kind: String
            let agentID: UUID?
            let inputIndices: [Int]?
            let offerTools: Bool
        }
        struct Edge: Decodable {
            let from, to: UUID
            let mapping, route: String
        }
    }
    private struct Run: Decodable {
        let id: UUID
        let workflow: Pin
        let state: String
        let inputs, outputs: [Pin]
        let steps: [Step]
        let receipts: [Receipt]
    }
    private struct Step: Decodable {
        let id: UUID
        let kind, state: String
        let attempt: Int
        let sources, lineage: [Pin]
        let output: Pin?
    }
    private struct Receipt: Decodable {
        let id, nodeID: UUID
        let kind, name, state, fingerprint, resultDigest: String
        let external: Bool
        let provider: String?
        let usage: Usage?
        struct Usage: Decodable { let inputTokens, outputTokens: Int }
    }
    private struct Artifact: Decodable { let record: Record }
    private struct Record: Decodable {
        let library, id, revision: UUID
        let author, space, kind: String
        let content: Content
        var ref: Pin { Pin(library: library, object: id, revision: revision, fragment: nil) }
    }
    private struct Content: Decodable {
        let fields: [String: String]
        let text: String
        let payload: Data?
        let links: [Pin]
        let fragments: [Fragment]
    }
    private struct Fragment: Decodable {
        let id: UUID
        let quote: String
        let anchor: Anchor
        struct Anchor: Decodable { let text: Position }
        struct Position: Decodable { let utf16, length: Int }
    }
    private struct Index: Decodable {
        let version: Int
        let entries: [Entry]
        struct Entry: Decodable {
            let fragment: UUID
            let origin: String
            let citations: [Int]
        }
    }
    private struct Collection: Decodable { let items, excluded: [Pin] }

    private static let kinds = ["tool", "condition", "agent", "agent", "map", "approval", "agent", "organize"]
    private static let model = "lifeos-qwen"

    static func verify(_ data: Data, endpoint: String) throws {
        guard (1...1_048_576).contains(data.count),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["format", "version", "agents", "workflows", "tools", "runs", "artifacts"],
              safe(object), let file = try? JSONDecoder().decode(Export.self, from: data),
              file.format == "org.lifeos.control", file.version == 1, file.agents.count == 3,
              file.workflows.count == 1, file.runs.count == 1, file.artifacts.count == 7, file.tools.count == 1,
              let tool = try? JSONDecoder().decode(Manifest.self, from: Data(file.tools[0].manifest.utf8)),
              tool.id == "lifeos_search", tool.operation == "search" else { throw Failure.structure }
        let run = file.runs[0]
        guard run.state == "completed", run.inputs.count == 3,
              Set(run.inputs.map(\.object)).count == 3,
              run.inputs.allSatisfy({ $0.library == run.workflow.library }),
              run.inputs.map({ $0.fragment != nil }) == [true, true, false],
              file.agents.allSatisfy({ agent in
                  agent.enabled && agent.memory.isEmpty && agent.allowed == nil &&
                      agent.environment.allowLoopback && !agent.environment.allowRemote &&
                      agent.profile.endpoint == endpoint && agent.profile.model == model &&
                      agent.profile.provider == "compatible"
              }), file.agents.flatMap(\.tools) == ["lifeos_search"] else { throw Failure.scope }
        try checkGraph(file.workflows[0], agents: file.agents, run: run)
        try checkReceipts(run)
        try checkOutputs(file.artifacts.map(\.record), run: run)
    }

    private static func safe(_ value: Any) -> Bool {
        if let text = value as? String {
            let forbidden = ["个人安排", "私人备注", "整理课堂问题", "课程讨论.m4a", "学习计划.pdf",
                             "authorization:", "bearer ", "file://", "/users/"]
            let lower = text.lowercased()
            return !forbidden.contains(where: lower.contains)
        }
        if let list = value as? [Any] { return list.allSatisfy(safe) }
        if let row = value as? [String: Any] {
            let keys = ["authorization", "apikey", "api_key", "credential", "credentials", "token",
                        "password", "secret", "bookmark", "keychain", "credentialscope"]
            return row.allSatisfy { !keys.contains($0.key.lowercased()) && safe($0.value) }
        }
        return true
    }

    private static func checkGraph(_ graph: Graph, agents: [Agent], run: Run) throws {
        let nodes = graph.nodes
        guard graph.id == run.workflow.object, nodes.map(\.kind) == kinds,
              nodes.map(\.id) == run.steps.map(\.id), run.steps.map(\.kind) == kinds,
              Set(nodes.map(\.id)).count == 8, !nodes.contains(where: \.offerTools),
              nodes[0].agentID == nodes[2].agentID,
              Set([2, 3, 6].compactMap { nodes[$0].agentID }) == Set(agents.map(\.id)),
              Set(agents.map(\.id)).count == 3,
              nodes[2].inputIndices == [1, 3], nodes[3].inputIndices == [2, 3],
              nodes[6].inputIndices == nil else { throw Failure.graph }
        let expected = [(0, 1, "references", "always"), (1, 2, "orderOnly", "whenTrue"),
                        (1, 3, "orderOnly", "whenTrue"), (1, 4, "references", "whenFalse"),
                        (2, 5, "findings", "always"), (3, 5, "findings", "always"),
                        (5, 6, "output", "always"), (6, 7, "references", "always")]
        guard graph.edges.count == expected.count else { throw Failure.graph }
        for (from, to, mapping, route) in expected {
            guard graph.edges.contains(where: {
                $0.from == nodes[from].id && $0.to == nodes[to].id && $0.mapping == mapping && $0.route == route
            }) else { throw Failure.graph }
        }
        for (index, step) in run.steps.enumerated() {
            let skipped = index == 4
            guard step.state == (skipped ? "skipped" : "completed"), step.attempt == (skipped ? 0 : 1),
                  (step.output == nil) == skipped, step.lineage == step.sources,
                  Set(step.sources).isSubset(of: run.inputs) else { throw Failure.scope }
        }
        guard run.steps[2].sources == [run.inputs[0], run.inputs[2]],
              run.steps[3].sources == [run.inputs[1], run.inputs[2]],
              run.steps[6].sources == run.inputs, run.steps[7].sources == run.inputs else { throw Failure.scope }
    }

    private static func checkReceipts(_ run: Run) throws {
        let calls = run.receipts
        guard calls.count == 7, Set(calls.map(\.id)).count == 7, Set(calls.map(\.nodeID)).count == 7,
              Set(calls.map(\.fingerprint)).count == 7 else { throw Failure.receipt }
        let expected = [("tool", "lifeos_search"), ("transform", "condition"),
                        ("model", model), ("model", model), ("", ""),
                        ("human", "approval"), ("model", model), ("organization", "organize")]
        for (index, step) in run.steps.enumerated() where index != 4 {
            guard let row = calls.first(where: { $0.nodeID == step.id }), row.state == "completed",
                  row.kind == expected[index].0, row.name == expected[index].1,
                  row.fingerprint.utf8.count == 64, row.resultDigest.utf8.count == 64 else { throw Failure.receipt }
            if row.kind == "model" {
                guard row.external, row.provider == "compatible", let usage = row.usage,
                      usage.inputTokens > 0, usage.outputTokens > 0 else { throw Failure.receipt }
            } else if row.external || row.usage != nil || row.provider != nil { throw Failure.receipt }
        }
    }

    private static func checkOutputs(_ records: [Record], run: Run) throws {
        let outputs = Set(run.outputs)
        guard run.outputs.count == 7, outputs.count == 7, outputs == Set(records.map(\.ref)),
              outputs == Set(run.steps.compactMap(\.output)), outputs.isDisjoint(with: run.inputs),
              outputs.allSatisfy({ $0.library == run.workflow.library }) else { throw Failure.output }
        let allowed = outputs.union(run.inputs)
        for (index, step) in run.steps.enumerated() where index != 4 {
            guard let record = records.first(where: { $0.ref == step.output }), record.author == "agent.control",
                  record.space == "study" else { throw Failure.output }
            let body = record.content
            guard body.fields["runID"] == run.id.uuidString, body.fields["stepID"] == step.id.uuidString,
                  Set(body.links).isSubset(of: allowed) else { throw Failure.scope }
            switch step.kind {
            case "agent":
                guard record.kind == "artifact", body.links.starts(with: step.sources) else { throw Failure.output }
                try checkReport(body, sources: step.sources.count, final: index == 6)
            case "organize":
                guard record.kind == "selection", body.links == run.inputs,
                      let data = body.payload, let pins = try? JSONDecoder().decode(Collection.self, from: data),
                      pins.items == run.inputs, pins.excluded.isEmpty else { throw Failure.output }
            default:
                guard record.kind == "org.lifeos.control.result", body.payload == nil, !body.text.isEmpty,
                      index != 1 || body.text == "true" else { throw Failure.output }
            }
        }
    }

    private static func checkReport(_ body: Content, sources: Int, final: Bool) throws {
        guard body.fields["verbatimEvidence"] == String(final), body.fields["facts"] == "unverified",
              body.fields["model"] == model, body.fields["provider"] == "compatible",
              let data = body.payload, let index = try? JSONDecoder().decode(Index.self, from: data),
              index.version == 1, index.entries.count == body.fragments.count,
              Set(body.fragments.map(\.id)).count == body.fragments.count else { throw Failure.citations }
        var quotes = [String](), links = [[Int]]()
        let text = body.text as NSString
        for (entry, fragment) in zip(index.entries, body.fragments) {
            let position = fragment.anchor.text
            guard entry.fragment == fragment.id, !entry.citations.isEmpty,
                  entry.citations.allSatisfy({ $0 > 0 && $0 <= sources }),
                  position.utf16 >= 0, position.length == fragment.quote.utf16.count,
                  position.utf16 <= text.length - position.length,
                  text.substring(with: NSRange(location: position.utf16, length: position.length)) == fragment.quote
            else { throw Failure.citations }
            if entry.origin == "model" {
                // The last input is the owner's claim. It is never evidence.
                guard entry.citations.allSatisfy({ $0 < sources }) else { throw Failure.citations }
                quotes.append(fragment.quote)
                links.append(entry.citations)
            } else if entry.origin != "comparison" { throw Failure.citations }
        }
        guard !quotes.isEmpty, !final || (quotes == ["先试两周", "周三晚复习"] && links == [[1], [2]])
        else { throw Failure.citations }
    }
}

#if os(macOS)
/// Test-runner-owned scratch space. Never take a path from the shell or the
/// document. Keep an open descriptor and reject links or changes of identity.
struct PrivateExportDirectory {
    private enum Failure: Error { case creation, unsafeOutput }
    private let descriptor: Int32
    let name: String
    let path: String
    let filename = "LifeOS-Run.json"
    // NSSavePanel may present the preset name without its extension. Never
    // edit or append it. The only file we accept afterwards is the JSON.
    var displayNames: [String] { [filename, "LifeOS-Run"] }

    init() throws {
        let leaf = "LO-" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20))
        let folder: String
        let shortPath = "/private/tmp/" + leaf
        if mkdir(shortPath, 0o700) == 0 {
            folder = shortPath
        } else {
            // A sandboxed test runner may only create its own temporary
            // directory. Keep that restriction and the identity checks below.
            guard errno == EPERM || errno == EACCES else { throw Failure.creation }
            let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            folder = base.appendingPathComponent(leaf, isDirectory: true).path
            guard mkdir(folder, 0o700) == 0 else { throw Failure.creation }
        }
        let fd = open(folder, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else {
            rmdir(folder)
            throw Failure.creation
        }
        descriptor = fd
        name = leaf
        path = folder
        guard available else {
            close(saved: false)
            throw Failure.creation
        }
    }

    private var intact: Bool {
        var opened = stat(), visible = stat()
        return fstat(descriptor, &opened) == 0 && lstat(path, &visible) == 0 &&
            (opened.st_mode & S_IFMT) == S_IFDIR && (opened.st_mode & 0o777) == 0o700 &&
            opened.st_uid == geteuid() && opened.st_dev == visible.st_dev && opened.st_ino == visible.st_ino
    }

    var available: Bool {
        intact && displayNames.allSatisfy { candidate in
            var entry = stat()
            return fstatat(descriptor, candidate, &entry, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
        }
    }

    func consume() throws -> Data {
        guard intact else { throw Failure.unsafeOutput }
        let fd = openat(descriptor, filename, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.unsafeOutput }
        defer { Darwin.close(fd) }
        var info = stat(), after = stat()
        let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_size > 0, info.st_size <= 1_048_576,
              let bytes = try? stream.read(upToCount: 1_048_577), bytes.count == info.st_size,
              fstatat(descriptor, filename, &after, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_dev == after.st_dev, info.st_ino == after.st_ino, info.st_size == after.st_size,
              unlinkat(descriptor, filename, 0) == 0, rmdir(path) == 0
        else { throw Failure.unsafeOutput }
        return bytes
    }

    func close(saved: Bool) {
        defer { Darwin.close(descriptor) }
        guard intact else { return }
        var entry = stat()
        if saved, fstatat(descriptor, filename, &entry, AT_SYMLINK_NOFOLLOW) == 0,
           (entry.st_mode & S_IFMT) == S_IFREG, entry.st_uid == geteuid(), entry.st_nlink == 1 {
            unlinkat(descriptor, filename, 0)
        }
        rmdir(path)
    }
}
#endif
