import Foundation
import LifeAgent
import LifeCore
#if os(Linux)
import Glibc
#else
import Darwin
#endif

struct CLIRecord<Value: Encodable>: Encodable {
    let ref: String
    let value: Value

    init(_ saved: SavedDefinition<Value>) where Value: Sendable {
        ref = saved.ref.url.absoluteString
        value = saved.value
    }
}

struct ControlCommand {
    static let help = """
    lifeos control template study NEW_FILE
    lifeos control convert FILE NEW_FILE
    lifeos control inspect FILE
    lifeos control sample NEW_DIRECTORY [--local MODEL ROOT_URL [--qwen-no-think] | --apple]
    lifeos control list DB agents|workflows|runs|schedules|imports [OFFSET]
    lifeos control show DB UUID_OR_URL
    lifeos control history DB RUN_URL [--limit N]
    lifeos control usage DB RUN_URL
    lifeos control import DB FILE --confirm SHA256
    lifeos control duplicate DB AGENT_OR_WORKFLOW_URL NAME
    lifeos control update DB URL FILE --confirm SHA256 [AGENT_URL...]
    lifeos control export DB PINNED_URL NEW_FILE [--include-outputs]
    lifeos control request DB WORKFLOW_URL [--id UUID] [INPUT_URL...]
    lifeos control preview DB RUN_URL
    lifeos control run DB RUN_URL --review SHA256 --read --write [--tool AGENT_UUID/TOOL]... [--loopback ROOT_URL]...
                     [--gate NODE_UUID] [--recovered] [--interactive-remote] [--stream]
    lifeos control cancel|pause|recover DB RUN_URL --confirm
    lifeos control reconcile DB RUN_URL CALL_UUID FINGERPRINT performed|not-sent PROOF_FILE
    lifeos control schedule|tools|knowledge|models help
    Use pinned lifeos:// references for selected items. FILE extensions: json, yaml, md, csv, zip.
    """

    static func url(_ path: String) -> URL { URL(fileURLWithPath: path) }

    static func pin(_ text: String) throws -> Reference {
        guard let url = URL(string: text) else { throw LibraryError.invalidReference }
        let ref = try Reference(url: url)
        guard ref.revision != nil else { throw LibraryError.invalidReference }
        return ref
    }

    static func uuid(_ text: String) throws -> UUID {
        guard let value = UUID(uuidString: text) else { throw ToolFailure.usage }
        return value
    }

    static func format(_ file: String) throws -> ExchangeFormat {
        guard let type = ExchangeFormat(pathExtension: url(file).pathExtension) else { throw ToolFailure.usage }
        return type
    }

    static func input(_ path: String, limit: Int = ControlExchange.maximumFileBytes) throws -> Data {
        let file = url(path)
        guard (try file.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
            throw LibraryError.invalidCommand
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw LibraryError.tooLarge }
        return data
    }

    static func output(_ bytes: Data, path: String) throws {
        try bytes.write(to: url(path), options: .withoutOverwriting)
        try json(["sha256": digest(bytes), "bytes": String(bytes.count)])
    }

    static func open(_ db: String, write: Bool = true) throws -> Library {
        let file = url(db)
        let reader = try Library(inspecting: file)
        return write ? try Library(at: file) : reader
    }

    private static func history(_ args: [String]) async throws {
        let store = ControlStore(library: try open(args[0], write: false))
        let ref = try pin(args[1])
        if args.count == 4 {
            guard args[2] == "--limit", let limit = Int(args[3]) else { throw ToolFailure.usage }
            struct Window: Encodable {
                let items: [CLIRecord<WorkflowRun>]
                let next: String?
            }
            let page = try await store.historyPage(of: ref, limit: limit)
            try json(Window(items: page.items.map(CLIRecord.init), next: page.next?.url.absoluteString))
            return
        }

        // Legacy output is one complete array, newest first, even when opened
        // from a valid earlier reference. Stream rather than retaining every
        // receipt and the complete serialized history at the same time.
        _ = try await store.library.read(ref)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let output = FileHandle.standardOutput
        var cursor: Reference? = ref.latest
        var first = true
        while let anchor = cursor {
            let page = try await store.historyPage(of: anchor)
            for run in page.items {
                try Task.checkCancellation()
                let bytes = try encoder.encode(CLIRecord(run))
                try output.write(contentsOf: Data((first ? "[\n" : ",\n").utf8))
                try output.write(contentsOf: bytes)
                first = false
            }
            cursor = page.next
        }
        try output.write(contentsOf: Data("\n]\n".utf8))
    }

    static func execute(_ arguments: [String]) async throws {
        _ = umask(0o077)
        guard let action = arguments.first, !["--help", "help"].contains(action) else { print(help); return }
        let args = Array(arguments.dropFirst())
        switch (action, args.count) {
        case ("template", 2) where args[0] == "study":
            try output(ControlBundle.study().encoded(as: format(args[1])), path: args[1])
        case ("convert", 2):
            let value = try ControlExchange.decode(input(args[0]), as: format(args[0]))
            _ = try ControlBundle.decode(value, as: .json)
            try output(ControlExchange.encode(value, as: format(args[1])), path: args[1])
        case ("inspect", 1):
            let bytes = try input(args[0])
            let value = try ControlBundle.decode(bytes, as: format(args[0]))
            struct Report: Encodable { let sha256: String; let bundle: ControlBundle }
            try json(Report(sha256: digest(bytes), bundle: value))
        case ("tools", _), ("knowledge", _): try await resources(action, args)
        case ("models", _): try await models(args)
        case ("schedule", _): try await schedule(args)
        case ("duplicate", 3), ("update", 5...): try await edit(action, args)
        case ("sample", 1...5):
            try await sample(args)
        case ("export", 3...4):
            guard args.count == 3 || args[3] == "--include-outputs" else { throw ToolFailure.usage }
            let source = ControlStore(library: try open(args[0], write: false))
            let value = try await source.bundle(for: pin(args[1]), includeOutputs: args.count == 4)
            try output(value.encoded(as: format(args[2])), path: args[2])
        case ("import", 4) where args[2] == "--confirm":
            let store = ControlStore(library: try open(args[0]))
            let preview = try store.reviewImport(input(args[1]), as: format(args[1]))
            guard preview.checksum == args[3] else { throw ControlFailure.stalePreview }
            try json(try await store.install(preview))
        case ("list", 2...3):
            let store = ControlStore(library: try open(args[0], write: false))
            guard let offset = args.count == 3 ? Int(args[2]) : 0, offset >= 0 else { throw ToolFailure.usage }
            switch args[1] {
            case "agents": try json(try await store.agents(offset: offset).map(CLIRecord.init))
            case "workflows": try json(try await store.workflows(offset: offset).map(CLIRecord.init))
            case "runs": try json(try await store.runs(offset: offset).map(CLIRecord.init))
            case "schedules": try json(try await store.schedules(offset: offset).map(CLIRecord.init))
            case "imports": try json(try await store.library.list(kind: ControlKind.imported, limit: 100, offset: offset))
            default: throw ToolFailure.usage
            }
        case ("show", 2):
            let db = try open(args[0], write: false)
            let ref = try UUID(uuidString: args[1]).map { Reference(library: db.id, object: $0) } ?? pin(args[1])
            let record = try await db.read(ref)
            switch record.kind {
            case ControlKind.run: try json(try await CLIRecord(ControlStore(library: db).run(record.ref)))
            case ControlKind.workflow: try json(try await CLIRecord(ControlStore(library: db).workflow(record.ref)))
            case ControlKind.agent: try json(try await CLIRecord(ControlStore(library: db).agent(record.ref)))
            case ControlKind.schedule: try json(try await CLIRecord(ControlStore(library: db).schedule(record.ref)))
            default: try json(record)
            }
        case ("usage", 2):
            let store = ControlStore(library: try open(args[0], write: false))
            let run = try await store.run(pin(args[1]))
            try json(ControlUsage(run.value))
        case ("history", 2), ("history", 4):
            try await history(args)
        case ("request", 2...68):
            var refs = Array(args.dropFirst(2))
            var id = UUID()
            if refs.first == "--id", refs.count >= 2 { id = try uuid(refs[1]); refs.removeFirst(2) }
            let scheduler = ControlScheduler(library: try open(args[0]))
            let result = try await scheduler.request(workflow: pin(args[1]), inputs: refs.map(pin), id: id)
            try json(CLIRecord(result))
        case ("preview", 2), ("run", 2...):
            try await start(args, preview: action == "preview")
        case ("cancel", 3), ("recover", 3), ("pause", 3):
            guard args[2] == "--confirm" else { throw ToolFailure.usage }
            let scheduler = ControlScheduler(library: try open(args[0]))
            let run = try await scheduler.store.run(pin(args[1]))
            var result = run
            if run.value.state == .running { result = try await scheduler.recover(run.ref) }
            else if action != "cancel" { throw ControlFailure.blocked }
            if action == "cancel", result.value.canRetry { result = try await scheduler.cancelInactive(result.ref) }
            try json(CLIRecord(result))
        case ("reconcile", 6):
            guard ["performed", "not-sent"].contains(args[4]) else { throw ToolFailure.usage }
            let scheduler = ControlScheduler(library: try open(args[0]))
            let result = try await scheduler.reconcile(pin(args[1]), operation: uuid(args[2]), fingerprint: args[3],
                                                       performed: args[4] == "performed", proof: input(args[5], limit: 65_536))
            try json(CLIRecord(result))
        default: throw ToolFailure.usage
        }
    }

    static func sample(_ args: [String]) async throws {
        let profile: ModelProfile
        switch args.count {
        case 1: profile = ModelProfile()
        case 2 where args[1] == "--apple": profile = ModelProfile(provider: .apple, contextTokens: 4_096)
        case 4...5 where args[1] == "--local" && (args.count == 4 || args[4] == "--qwen-no-think"):
            profile = ModelProfile(provider: .lmStudio, endpoint: args[3], model: args[2],
                                   timeoutSeconds: 600, inputUSDPerMillion: 0, outputUSDPerMillion: 0,
                                   qwenNoThink: args.count == 5 ? true : nil)
        default: throw ToolFailure.usage
        }
        let bundle = try ControlBundle.study(profile: profile)
        let path = url(args[0])
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let db = try Library(at: path.appendingPathComponent("LifeOS.sqlite"))
        let records = try await SampleLibrary.populate(db)
        let inputs = [records[0].ref(records[0].content.fragments[1].id),
                      records[1].ref(records[1].content.fragments[0].id), records[4].ref]
        let scheduler = ControlScheduler(library: db)
        let preview = try scheduler.store.reviewImport(bundle.encoded(as: .json), as: .json)
        let installed = try await scheduler.store.install(preview)
        let run = try await scheduler.request(workflow: installed.workflows[0], inputs: inputs)
        try json(CLIRecord(run))
    }

    private struct Preview: Encodable {
        let run: CLIRecord<WorkflowRun>
        let workflow: CLIRecord<WorkflowDefinition>
        let agents: [CLIRecord<AgentDefinition>]
        let requiredTools: [String]
        let offeredTools: [String]
        let tools: [ControlTool]
        let catalogRevision: Reference?
        let excerpts: [Excerpt]
        let assignments: [String: [Reference]]
        let priorOutputs: [Excerpt]
        let recovered: Bool
        let gate: WorkflowNode?
        let gateValues: [String]
    }

    private static func grantName(_ grant: ToolGrant) -> String { grant.agent.uuidString + "/" + grant.tool }

    static func start(_ args: [String], preview: Bool) async throws {
        let identity = try ResourceCommand.fileIdentity(url(args[0]), folder: false)
        let scheduler = ControlScheduler(library: try open(args[0], write: !preview))
        let ticket = try await scheduler.preview(pin(args[1]))
        let review = Preview(run: CLIRecord(ticket.run), workflow: CLIRecord(ticket.workflow),
                             agents: ticket.agents.map(CLIRecord.init), requiredTools: ticket.requiredTools.map(grantName).sorted(),
                             offeredTools: ticket.offeredTools.map(grantName).sorted(), tools: try ticket.tools.map(ControlTool.init),
                             catalogRevision: ticket.catalogRevision, excerpts: ticket.excerpts,
                             assignments: Dictionary(uniqueKeysWithValues: ticket.assignments.map { ($0.key.uuidString, $0.value) }),
                             priorOutputs: ticket.priorOutputs, recovered: ticket.recovered,
                             gate: ticket.gate, gateValues: ticket.gateValues)
        let fingerprint = try copyChecksum("run", review, file: args[0], identity: identity)
        if preview {
            try json(CLIReview(sha256: fingerprint, preview: review))
            return
        }
        var options = args.dropFirst(2)
        guard options.popFirst() == "--review", options.popFirst() == fingerprint else {
            throw ControlFailure.stalePreview
        }
        var approval = ControlApproval()
        var local = Set<String>()
        var stream = false
        while let option = options.popFirst() {
            switch option {
            case "--read": approval.read = true
            case "--write": approval.write = true
            case "--recovered": approval.confirmedRecovery = true
            case "--interactive-remote":
                guard isatty(STDIN_FILENO) == 1, isatty(STDERR_FILENO) == 1 else { throw ControlFailure.approvalRequired }
                approval.requestRemoteApproval = true
            case "--stream": stream = true
            case "--loopback":
                guard let text = options.popFirst() else { throw ToolFailure.usage }
                local.insert(text)
            case "--gate":
                guard let text = options.popFirst() else { throw ToolFailure.usage }
                approval.gate = try uuid(text)
            case "--tool":
                guard let text = options.popFirst(), let tool = ticket.offeredTools.first(where: { grantName($0) == text })
                else { throw ControlFailure.toolDenied }
                approval.tools.insert(tool)
            default: throw ToolFailure.usage
            }
        }
        let loops = Set(ticket.pendingModels.filter { $0.usesNetwork && !$0.isRemote }.map(\.endpoint))
        guard local == loops else { throw ControlFailure.approvalRequired }
        approval.loopback = !local.isEmpty
        let destinations = local, display = stream, confirmation = TerminalConfirmation()
        let done = try await scheduler.start(ticket, approval: approval) { proposal in
            if !proposal.request.profile.isRemote { return destinations.contains(proposal.request.profile.endpoint) }
            return try await confirmation.ask(proposal)
        } stream: { update in
            guard display else { return }
            // JSON escaping prevents an untrusted stream from issuing terminal control sequences.
            let event = ["node": update.nodeID.uuidString, "call": update.callID.uuidString, "delta": update.delta]
            if let encoded = try? JSONEncoder().encode(event) { try? FileHandle.standardError.write(contentsOf: encoded + Data([10])) }
        }
        try json(CLIRecord(done))
    }
}

private actor TerminalConfirmation {
    func ask(_ proposal: DeliveryPreview) throws -> Bool {
        try Task.checkCancellation()
        guard let url = proposal.request.destination else { return false }
        let err = FileHandle.standardError
        let details = ["model": proposal.request.profile.model, "destination": url.absoluteString,
                       "maxUSD": proposal.request.maximumCostUSD.map { String($0) } ?? "unknown",
                       "node": proposal.node.name, "run": proposal.runID.uuidString]
        try err.write(contentsOf: JSONEncoder().encode(details) + Data([10]))
        try err.write(contentsOf: proposal.request.payload)
        try err.write(contentsOf: Data("\nApprove THIS delivery by typing \(proposal.fingerprint) then Return\n".utf8))
        return readLine() == proposal.fingerprint
    }
}
