import Foundation
import LifeCore
import LifeAgent

enum ToolFailure: Error { case usage, assertion(String) }

func require(_ result: Bool, _ name: String) throws {
    if !result { throw ToolFailure.assertion(name) }
}

func json(_ value: some Encodable) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    print(String(decoding: try encoder.encode(value), as: UTF8.self))
}

@main
enum Tool {
    static let usage = """
    lifeos --version
    lifeos sample NEW_DIRECTORY
    lifeos check LIBRARY.sqlite
    lifeos repair-index LIBRARY.sqlite NEW_RECOVERY_DIRECTORY
    lifeos export LIBRARY.sqlite NEW_ARCHIVE_DIRECTORY
    lifeos restore ARCHIVE_DIRECTORY NEW_LIBRARY.sqlite
    lifeos compose NEW_LIBRARY.sqlite FULL_ARCHIVE [FULL_ARCHIVE ...]
    lifeos routes LIBRARY.sqlite LIFEOS_URL
    lifeos reference LIFEOS_URL
    lifeos benchmark OBJECT_COUNT [NEW_DIRECTORY]
    lifeos profile-migration SYNTHETIC_COPY.sqlite
    lifeos crash-test
    lifeos mcp-sample
    lifeos control help
    """
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        do {
            let url: (String) -> URL = { URL(fileURLWithPath: $0) }
            switch (args.first, args.count) {
            case ("--version", 1): print("LifeOS 0.3.0")
            case ("control", _): try await ControlCommand.execute(Array(args.dropFirst()))
            case ("sample", 2): try await Acceptance.run(at: url(args[1]))
            case ("check", 2):
                let report = try await Library(inspecting: url(args[1])).check()
                try json(report)
                if report.issueCount > 0 { exit(1) }
            case ("repair-index", 3):
                let source = url(args[1])
                _ = try Library(inspecting: source)
                let report = try await Library(at: source).repairIndexes(recoveryPoint: url(args[2]))
                try json(report)
                if report.issueCount > 0 { exit(1) }
            case ("export", 3):
                try await Library(inspecting: url(args[1])).export(to: url(args[2]))
                try json(Library.preview(from: url(args[2])))
            case ("restore", 3):
                let store = try await Library.restore(from: url(args[1]), to: url(args[2]))
                let report = try await store.check()
                try json(report)
                if report.issueCount > 0 { exit(1) }
            case ("compose", 3...):
                let store = try await Library.compose(from: args.dropFirst(2).map(url), to: url(args[1]))
                try json(try await store.check())
            case ("routes", 3):
                guard let link = URL(string: args[2]) else { throw LibraryError.invalidReference }
                let refs = try await Library(inspecting: url(args[1])).migrationCandidates(for: Reference(url: link))
                try json(refs.map { $0.url.absoluteString })
            case ("reference", 2):
                guard let link = URL(string: args[1]) else { throw LibraryError.invalidReference }
                try json(Reference(url: link))
            case ("profile-migration", 2): try await profileMigration(at: url(args[1]))
            case ("benchmark", 2...3):
                guard let n = Int(args[1]), (100...1_000_000).contains(n) else { throw ToolFailure.usage }
                try await benchmark(objects: n, saving: args.count > 2 ? url(args[2]) : nil)
            case ("crash-test", 1): try await crashTest()
            case ("mcp-sample", 1): try await serveSyntheticLibrary()
            case ("--isolated-child", 1): try await interruptedChild()
            case ("--help", _), ("help", _), (nil, _): print(usage)
            default: throw ToolFailure.usage
            }
        } catch {
            let message: String
            switch error {
            case ToolFailure.usage: message = args.first == "control" ? ControlCommand.help : usage
            case let issue as ControlFailure: message = issue.rawValue
            case let issue as ToolboxError: message = issue.rawValue
            case let issue as ExchangeError: message = issue.rawValue
            case let issue as ModelError: message = issue.code
            case let issue as KnowledgeError: message = issue.rawValue
            case ToolFailure.assertion(let operation): message = "Failed check: \(operation)"
            case let issue as LibraryError: message = issue.rawValue
            case let issue as StoreFailure: message = issue.description
            default: message = String(describing: type(of: error))
            }
            FileHandle.standardError.write(Data(("LifeOS: \(message)\n").utf8))
            exit(1)
        }
    }
}
