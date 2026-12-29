import Foundation
import LifeAgent
import LifeCore
#if os(Linux)
import Glibc
#else
import Darwin
#endif

extension ControlCommand {
    static func resources(_ group: String, _ args: [String]) async throws {
        guard group == "tools" || group == "knowledge" else { throw ToolFailure.usage }
        if args.isEmpty || args == ["help"] || args == ["--help"] {
            print(group == "tools" ? toolHelp : knowledgeHelp)
            return
        }
        guard args.count >= 2, args.count <= 200 else { throw ToolFailure.usage }
        let command = try ResourceCommand(args: args)
        if group == "tools" { try await command.tools() }
        else { try await command.knowledge() }
    }

    static let toolHelp = """
    lifeos control tools list DB
    lifeos control tools inspect DB FILE [--tool NAME]
    lifeos control tools versions DB NAME
    lifeos control tools export DB NAME NEW_FILE
    lifeos control tools install DB FILE [--tool NAME] [--allow CAPABILITY --confirm SHA256]
    lifeos control tools enable DB NAME [--allow CAPABILITY --confirm SHA256]
    lifeos control tools disable|uninstall DB NAME [--confirm SHA256]
    lifeos control tools rollback DB NAME VERSION [--allow CAPABILITY --confirm SHA256]
    lifeos control tools call DB NAME ARGUMENTS_JSON PIN... [--read --confirm SHA256]
    lifeos control tools mcp DB --tool NAME [--tool NAME]... PIN...
                          [--calls N] [--bytes N] [--seconds N] [--read --confirm SHA256]
    Run without approval flags for a review. Check its sha256, tools, capabilities and exact input order.
    FILE accepts tool JSON and control bundles in JSON, YAML, Markdown, CSV or ZIP.
    Use --tool NAME to pick one extension from a bundle. No other definitions are installed.
    If tools.enableRequired is returned, review and approve tools enable separately.
    PIN is a pinned lifeos:// URL. Use one-based index in a call file and the approved ref in MCP.
    Only the approved mcp command consumes stdin. Never give the MCP client the host approval channel.
    """

    static let knowledgeHelp = """
    lifeos control knowledge list DB
    lifeos control knowledge local DB DIRECTORY NAME SPACE [OPTIONS]
    lifeos control knowledge github DB OWNER REPO REF NAME SPACE [--subdirectory SUBFOLDER] [OPTIONS]
    lifeos control knowledge sync DB BINDING_PIN [--folder DIRECTORY] [OPTIONS]
    lifeos control knowledge detach DB BINDING_PIN [--confirm SHA256]
    SPACE is study, work, personal or restricted. Each local sync needs the directory again.
    A public GitHub source first prints a read request. Pass --github SHA256 to approve one read.
    Review the numbered files. Add --text to see the frozen text and any proposed prior version.
    Repeat with --select 1,3 --confirm SHA256 to save exactly those documents.
    Use the latest binding ref returned by list for sync and detach. Detaching keeps saved versions.
    """
}

/// All options are local host inputs. Never parse an approval, library path,
/// tool declaration or source from an MCP frame.
struct ResourceCommand {
    let action: String
    let db: String
    let identity: String
    var fields = [String]()
    var flags = [String: [String]]()
    var confirmation: String? { value("--confirm") }
    var commit: Bool { confirmation != nil }

    init(args: [String]) throws {
        action = args[0]
        db = args[1]
        identity = try Self.fileIdentity(ControlCommand.url(db), folder: false)
        var rest = args.dropFirst(2)
        while let next = rest.popFirst() {
            guard next.hasPrefix("--") else { fields.append(next); continue }
            guard flags[next] == nil || ["--tool", "--allow"].contains(next) else { throw ToolFailure.usage }
            if ["--read", "--text"].contains(next) { flags[next] = ["yes"]; continue }
            guard let argument = rest.popFirst(), !argument.hasPrefix("--"), !argument.isEmpty
            else { throw ToolFailure.usage }
            flags[next, default: []].append(argument)
        }
        if let confirmation, !Self.isHash(confirmation) { throw ControlFailure.stalePreview }
    }

    static func fileIdentity(_ url: URL, folder: Bool) throws -> String {
        var info = stat()
        let expected = folder ? S_IFDIR : S_IFREG
        guard url.isFileURL, lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == expected
        else { throw LibraryError.invalidCommand }
        return "\(info.st_dev)/\(info.st_ino)"
    }

    static func isHash(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy("0123456789abcdef".utf8.contains)
    }

    func library(write: Bool) throws -> Library {
        let library = try ControlCommand.open(db, write: write)
        guard try Self.fileIdentity(ControlCommand.url(db), folder: false) == identity
        else { throw ControlFailure.stalePreview }
        return library
    }

    func value(_ key: String) -> String? { flags[key]?.first }

    func require(_ count: Int, allowing options: Set<String> = []) throws {
        guard fields.count == count, options.isSuperset(of: flags.keys) else { throw ToolFailure.usage }
    }

    func limit(_ key: String, fallback: Int, maximum: Int) throws -> Int {
        guard let raw = value(key) else { return fallback }
        guard let number = Int(raw), (1...maximum).contains(number), String(number) == raw
        else { throw ToolFailure.usage }
        return number
    }

    /// Exclude local paths and device IDs from output. Bind owner review to
    /// this physical copy, exact revision, operation and canonical payload.
    func review<Value: Encodable>(_ operation: String, _ value: Value, library: Library,
                                  source: String = "") throws -> ResourceReview<Value> {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let prefix = ["org.lifeos.review/1", operation, library.id.uuidString, String(library.isRecovered),
                      identity, source, ""].joined(separator: "\u{0}")
        let hash = try digest(Data(prefix.utf8) + encoder.encode(value))
        return ResourceReview(action: operation, library: library.id, recovered: library.isRecovered,
                              sha256: hash, preview: value)
    }

    func confirmed<T>(_ review: ResourceReview<T>) throws -> Bool {
        guard let confirmation else { try json(review); return false }
        guard confirmation == review.sha256 else { throw ControlFailure.stalePreview }
        return true
    }
}

struct ResourceReview<Value: Encodable>: Encodable {
    let action: String
    let library: UUID
    let recovered: Bool
    let sha256: String
    let preview: Value
}
