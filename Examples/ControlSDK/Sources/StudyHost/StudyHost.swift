import Foundation
import LifeAgent
import LifeCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum HostError: String, Error {
    case usage, createDirectory, fixture, scope, declined, checkpoint, toolResult, citation, export
}

@main
enum StudyHost {
    static let usage = """
    study-host demo NEW_DIRECTORY [--approve-synthetic]
    study-host inspect DIRECTORY
    study-host export DIRECTORY NEW_FILE [--include-outputs]
    """

    static func main() async {
        _ = umask(0o077)
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args.isEmpty || args == ["--help"] { print(usage); return }
            guard args.count >= 2 else { throw HostError.usage }
            let root = URL(fileURLWithPath: args[1], isDirectory: true)
            let file = root.appendingPathComponent("Study.sqlite")
            switch args[0] {
            case "demo":
                let automatic = args.count == 3 && args[2] == "--approve-synthetic"
                guard automatic || (args.count == 2 && isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1)
                else { throw HostError.usage }
                guard mkdir(root.path, 0o700) == 0 else { throw HostError.createDirectory }
                let done = try await demo(file, automatic: automatic)
                let store = ControlStore(library: try Library(inspecting: file))
                let checksum = try await export(done, store: store, to: root.appendingPathComponent("Study.zip"),
                                                includeOutputs: true)
                try await inspect(done, store: store, checksum: checksum)
            case "inspect", "export":
                let store = ControlStore(library: try Library(inspecting: file))
                let runs = try await store.runs(limit: 2)
                guard runs.count == 1, let saved = runs.first else { throw HostError.fixture }
                if args[0] == "inspect" {
                    guard args.count == 2 else { throw HostError.usage }
                    try await inspect(saved, store: store)
                } else {
                    guard args.count == 3 || (args.count == 4 && args[3] == "--include-outputs")
                    else { throw HostError.usage }
                    let hash = try await export(saved, store: store, to: URL(fileURLWithPath: args[2]),
                                                includeOutputs: args.count == 4)
                    try printJSON(["sha256": hash, "ref": saved.ref.url.absoluteString])
                }
            default: throw HostError.usage
            }
        } catch {
            let code = (error as? HostError)?.rawValue ?? (error as? ControlFailure)?.rawValue
                ?? (error as? ToolboxError)?.rawValue ?? (error as? LibraryError)?.rawValue
                ?? (error as? ExchangeError)?.rawValue ?? "failed"
            let message = code == "usage" ? usage : code
            FileHandle.standardError.write(Data((message + "\n").utf8))
            exit(1)
        }
    }

    static func accept(_ question: String, details: some Encodable, automatic: Bool) throws -> Bool {
        if automatic { return true }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let output = FileHandle.standardError
        try output.write(contentsOf: encoder.encode(details))
        try output.write(contentsOf: Data("\n\(question)？输入 yes 批准，其他输入拒绝。\n".utf8))
        return readLine() == "yes"
    }

    private static func demo(_ database: URL, automatic: Bool) async throws -> SavedRun {
        let scheduler = ControlScheduler(library: try Library(at: database))
        let study = try await Study.make(in: scheduler, automatic: automatic)
        let id = UUID()
        let saved = try await scheduler.request(workflow: study.workflow.ref, inputs: study.inputs, id: id)
        let duplicate = try await scheduler.request(workflow: study.workflow.ref, inputs: study.inputs, id: id)
        guard duplicate.ref == saved.ref else { throw HostError.checkpoint }

        // Installation cannot substitute for the per-Agent execution grant.
        let incomplete = try await scheduler.preview(saved.ref)
        do {
            try await scheduler.start(incomplete, approval: ControlApproval(read: true, write: true))
            throw HostError.scope
        } catch ControlFailure.approvalRequired { /* a fresh ticket is required below */ }
        let paused = try await study.execute(saved, in: scheduler, atGate: false, automatic: automatic)
        await scheduler.shutdown()

        let resumed = ControlScheduler(library: try Library(at: database))
        let checkpoint = try await resumed.store.run(id)
        guard checkpoint.ref == paused.ref else { throw HostError.checkpoint }
        try await study.verifyReports(checkpoint, in: resumed.store.library)
        let done = try await study.execute(checkpoint, in: resumed, atGate: true, automatic: automatic)
        await resumed.shutdown()
        let run = done.value
        guard run.state == .completed, run.spend.modelCalls == 0, run.spend.toolCalls == 1,
              run.receipts.allSatisfy({ !$0.external && $0.state == .completed }),
              run.receipts.starts(with: checkpoint.value.receipts),
              run.steps.allSatisfy({ $0.state == .completed && $0.attempt == 1 }),
              run.steps.last?.sources == study.inputs
        else { throw HostError.checkpoint }
        return done
    }

    private static func inspect(_ saved: SavedRun, store: ControlStore, checksum: String? = nil) async throws {
        struct Revision: Encodable {
            let ref: String
            let recordedMS: Int64
            let state: String
            let receiptCount: Int
        }
        struct Inspection: Encodable {
            let ref: String
            let state: String
            let history: [Revision]
            let historyPages: Int
            let steps: [StepRun]
            let receipts: [ControlReceipt]
            let spend: ControlSpend
            let zipSHA256: String?
        }
        // Keep only the summary across pages. The cursor is a pinned version,
        // so a concurrently appended checkpoint cannot shift the next page.
        var history: [Revision] = []
        var pages = 0
        var cursor: Reference? = saved.ref
        while let anchor = cursor {
            try Task.checkCancellation()
            let page = try await store.historyPage(of: anchor, limit: 12)
            guard page.items.first?.ref == anchor else { throw HostError.checkpoint }
            history.append(contentsOf: page.items.map {
                Revision(ref: $0.ref.url.absoluteString, recordedMS: $0.recordedMS,
                         state: $0.value.state.rawValue, receiptCount: $0.value.receipts.count)
            })
            pages += 1
            cursor = page.next
        }
        history.reverse()
        guard history.last?.ref == saved.ref.url.absoluteString else { throw HostError.checkpoint }
        try printJSON(Inspection(ref: saved.ref.url.absoluteString, state: saved.value.state.rawValue,
                                 history: history, historyPages: pages,
                                 steps: saved.value.steps, receipts: saved.value.receipts,
                                 spend: saved.value.spend, zipSHA256: checksum))
    }

    private static func export(_ saved: SavedRun, store: ControlStore, to file: URL,
                               includeOutputs: Bool) async throws -> String {
        guard let format = ExchangeFormat(pathExtension: file.pathExtension) else { throw HostError.usage }
        let bundle = try await store.bundle(for: saved.ref, includeOutputs: includeOutputs)
        let bytes = try bundle.encoded(as: format)
        guard try ControlBundle.decode(bytes, as: format) == bundle else { throw HostError.export }
        try bytes.write(to: file, options: .withoutOverwriting)
        return digest(bytes)
    }

    private static func printJSON(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(value), as: UTF8.self))
    }
}
