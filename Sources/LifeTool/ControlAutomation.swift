import Foundation
import LifeAgent
import LifeCore
#if os(macOS)
import IOKit
import IOKit.pwr_mgt
import Synchronization
#endif

struct CLIReview<Value: Encodable>: Encodable {
    let sha256: String
    let preview: Value
}

extension ControlCommand {
    static func checksum(_ value: some Encodable) throws -> String {
        let writer = JSONEncoder()
        writer.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try digest(writer.encode(value))
    }

    /// A copied DB can have identical UUIDs, revisions and restored flags.
    /// Bind the reviewed bytes to a physical file without printing its path,
    /// inode or device number. This digest never substitutes for --read etc.
    static func copyChecksum(_ operation: String, _ value: some Encodable, file: String,
                             identity: String) throws -> String {
        guard try ResourceCommand.fileIdentity(url(file), folder: false) == identity
        else { throw ControlFailure.stalePreview }
        return try checksum(["org.lifeos.control.approval/1", operation, identity, checksum(value)])
    }

    static func edit(_ action: String, _ args: [String]) async throws {
        let store = ControlStore(library: try open(args[0]))
        let base = try pin(args[1])
        let record = try await store.library.read(base)
        guard base == record.ref else { throw LibraryError.invalidReference }
        if action == "duplicate" {
            switch record.kind {
            case ControlKind.agent:
                let saved = try await store.agent(base)
                try json(try await CLIRecord(store.save(saved.value.copy(named: args[2]))))
            case ControlKind.workflow:
                let saved = try await store.workflow(base)
                try json(try await CLIRecord(store.save(saved.value.copy(named: args[2]), using: saved.links)))
            default: throw ToolFailure.usage
            }
            return
        }
        let bytes = try input(args[2])
        guard args[3] == "--confirm", digest(bytes) == args[4] else { throw ControlFailure.stalePreview }
        let bundle = try ControlBundle.decode(bytes, as: format(args[2]))
        switch record.kind {
        case ControlKind.agent:
            guard args.count == 5, bundle.agents.count == 1, let item = bundle.agents.first, item.id == base.object,
                  bundle.workflows.isEmpty else { throw ToolFailure.usage }
            try json(try await CLIRecord(store.save(item, replacing: base)))
        case ControlKind.workflow:
            guard bundle.workflows.count == 1, let graph = bundle.workflows.first, graph.id == base.object
            else { throw ToolFailure.usage }
            let reviewed = try args.dropFirst(5).map(pin)
            guard reviewed.map(\.object) == graph.agentIDs else { throw ControlFailure.approvalRequired }
            for ref in reviewed {
                let live = try await store.agent(ref)
                guard bundle.agents.contains(live.value) else { throw ControlFailure.stalePreview }
            }
            try json(try await CLIRecord(store.save(graph, replacing: base, using: reviewed)))
        default: throw ToolFailure.usage
        }
    }

    static func models(_ args: [String]) async throws {
        if args.isEmpty || args == ["help"] || args == ["--help"] {
            print("""
            lifeos control models list apple|source
            lifeos control models list lmStudio|compatible ENDPOINT [--confirm SHA256]
            """)
            return
        }
        guard args.count >= 2, args[0] == "list", let provider = ModelProvider(rawValue: args[1]) else {
            throw ToolFailure.usage
        }
        if provider == .apple || provider == .source {
            guard args.count == 2 else { throw ToolFailure.usage }
            return try json(try await ModelGateway().discover(profile: .init(provider: provider), authorize: {}))
        }
        guard args.count == 3 || args.count == 5 else { throw ToolFailure.usage }
        let profile = ModelProfile(provider: provider, endpoint: args[2], model: "discovery")
        try profile.validate()
        let request = ["provider": provider.rawValue, "root": profile.endpoint, "method": "GET models",
                       "credential": "anonymous (CLI has no access to app Keychain)"]
        let fingerprint = try checksum(request)
        if args.count == 3 { return try json(CLIReview(sha256: fingerprint, preview: request)) }
        guard args[3] == "--confirm", args[4] == fingerprint else { throw ControlFailure.approvalRequired }
        try json(try await ModelGateway().discover(profile: profile, authorize: { try Task.checkCancellation() }))
    }

    private struct LocalReview: Encodable {
        let rule: CLIRecord<ControlSchedule>
        let workflow: CLIRecord<WorkflowDefinition>
        let agents: [CLIRecord<AgentDefinition>]
        let tools: [ControlTool]
        let catalogRevision: Reference?
        let grants: [String]
        let excerpts: [Excerpt]
        let assignments: [String: [Reference]]
        let recovered: Bool
    }

    static func schedule(_ args: [String]) async throws {
        if args.isEmpty || args == ["help"] || args == ["--help"] {
            print("""
            lifeos control schedule create DB WORKFLOW_URL NAME once UTC_MS [INPUT_URL...]
            lifeos control schedule create DB WORKFLOW_URL NAME every NEXT_MS PERIOD_MS coalesce|skip [INPUT_URL...]
            lifeos control schedule create DB WORKFLOW_URL NAME edits INPUT_URL...
            lifeos control schedule create DB WORKFLOW_URL NAME network [INPUT_URL...]
            lifeos control schedule tick DB RULE_URL [--network-restored]
            lifeos control schedule watch DB RULE_URL SECONDS
            lifeos control schedule review DB RULE_URL
            lifeos control schedule auto DB RULE_URL SECONDS COUNT --review SHA256 --read --write
                [--tool AGENT_UUID/TOOL]... [--recovered]
            lifeos control schedule retire DB RULE_URL --confirm
            """)
            return
        }
        guard args.count >= 3 else { throw ToolFailure.usage }
        let identity = try ResourceCommand.fileIdentity(url(args[1]), folder: false)
        let engine = ControlScheduler(library: try open(args[1], write: args[0] != "review"))
        let host = ControlSchedules(scheduler: engine)
        let base = try pin(args[2])
        switch (args[0], args.count) {
        case ("create", 5...):
            var tail = args.dropFirst(5)
            let trigger: ControlTrigger
            switch args[4] {
            case "once":
                guard let text = tail.popFirst(), let ms = Int64(text) else { throw ToolFailure.usage }
                trigger = .once(atMS: ms)
            case "every":
                guard let text = tail.popFirst(), let ms = Int64(text),
                      let interval = tail.popFirst(), let period = Int64(interval),
                      let type = tail.popFirst(), let policy = ControlTrigger.Missed(rawValue: type)
                else { throw ToolFailure.usage }
                trigger = .interval(nextMS: ms, periodMS: period, missed: policy)
            case "edits": trigger = .editedSources
            case "network": trigger = .networkRestored
            default: throw ToolFailure.usage
            }
            let rule = ControlSchedule(name: args[3], workflow: base, inputs: try tail.map(pin), trigger: trigger)
            try json(try await CLIRecord(host.register(rule)))
        case ("retire", 4) where args[3] == "--confirm":
            try json(try await CLIRecord(host.retire(base)))
        case ("tick", 3...4):
            guard args.count == 3 || args[3] == "--network-restored" else { throw ToolFailure.usage }
            try await host.arm(base)
            let result = try await host.tick(base.object, networkRestored: args.count == 4)
            try json(result.map(CLIRecord.init))
        case ("review", 3), ("auto", 9...):
            let plan = try await host.localPreview(base)
            let review = LocalReview(rule: CLIRecord(plan.schedule), workflow: CLIRecord(plan.workflow),
                                     agents: plan.agents.map(CLIRecord.init), tools: try plan.tools.map(ControlTool.init),
                                     catalogRevision: plan.catalogRevision,
                                     grants: plan.requiredTools.map { $0.agent.uuidString + "/" + $0.tool }.sorted(),
                                     excerpts: plan.excerpts, assignments: Dictionary(uniqueKeysWithValues:
                                        plan.assignments.map { ($0.key.uuidString, $0.value) }), recovered: plan.recovered)
            let hash = try copyChecksum("schedule", review, file: args[1], identity: identity)
            if args[0] == "review" { return try json(CLIReview(sha256: hash, preview: review)) }
            guard let seconds = Int(args[3]), let count = Int(args[4]), (1...86_400).contains(seconds),
                  args[5] == "--review", args[6] == hash, args[7] == "--read", args[8] == "--write"
            else { throw ControlFailure.approvalRequired }
            var flags = args.dropFirst(9)
            var approval = ControlApproval(read: true, write: true)
            while let flag = flags.popFirst() {
                if flag == "--recovered" { approval.confirmedRecovery = true; continue }
                guard flag == "--tool", let name = flags.popFirst(),
                      let grant = plan.offeredTools.first(where: { $0.agent.uuidString + "/" + $0.tool == name })
                else { throw ToolFailure.usage }
                approval.tools.insert(grant)
            }
            #if os(macOS)
            let power = AutomaticPowerObserver(plan)
            defer { withExtendedLifetime(power) {} }
            #endif
            try await host.armLocal(plan, approval: approval, repetitions: count, validFor: Double(seconds))
            try await watch(host, id: base.object, seconds: seconds)
        case ("watch", 4):
            guard let seconds = Int(args[3]), (1...86_400).contains(seconds) else { throw ToolFailure.usage }
            try await host.arm(base)
            try await watch(host, id: base.object, seconds: seconds)
        default: throw ToolFailure.usage
        }
    }

    private static func watch(_ host: ControlSchedules, id: UUID, seconds: Int) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(seconds))
        while await host.armedIDs.contains(id), ContinuousClock.now < end {
            if let run = try await host.tick(id) {
                let line = try JSONEncoder().encode(CLIRecord(run))
                try FileHandle.standardOutput.write(contentsOf: line + Data([10]))
                guard run.value.state == .completed else { break }
            }
            if await host.armedIDs.contains(id) { try await Task.sleep(for: .seconds(1)) }
        }
        await host.disarm(id)
    }
}

#if os(macOS)
/// The CLI runs without NSApplication or a GUI session. A power notification
/// revokes automatic work synchronously. Dual clocks on the permit also cover
/// missed notifications and hosts where power observation is unavailable.
private final class AutomaticPowerObserver {
    private final class Signal: Sendable {
        let review: LocalSchedulePreview
        let connection = Mutex<io_connect_t>(0)

        init(_ review: LocalSchedulePreview) { self.review = review }

        func receive(_ message: UInt32, _ argument: UnsafeMutableRawPointer?) {
            // IOMessage.h encodes these through C function-like macros.
            let canSleep: UInt32 = 0xe000_0270     // kIOMessageCanSystemSleep
            let willSleep: UInt32 = 0xe000_0280    // kIOMessageSystemWillSleep
            let poweredOn: UInt32 = 0xe000_0300    // kIOMessageSystemHasPoweredOn
            if message == willSleep || message == poweredOn { review.interruptForSleep() }
            if message == canSleep || message == willSleep {
                // Never veto sleep or wait for asynchronous cleanup here.
                let root = connection.withLock { $0 }
                _ = IOAllowPowerChange(root, Int(bitPattern: argument))
            }
        }
    }

    private let signal: Signal
    private let queue = DispatchQueue(label: "org.lifeos.cli.power")
    private var port: IONotificationPortRef?
    private var notifier: io_object_t = 0

    init(_ review: LocalSchedulePreview) {
        let signal = Signal(review)
        self.signal = signal
        let connection = IORegisterForSystemPower(Unmanaged.passUnretained(signal).toOpaque(), &port, {
            context, _, message, argument in
            guard let context else { return }
            Unmanaged<Signal>.fromOpaque(context).takeUnretainedValue().receive(message, argument)
        }, &notifier)
        signal.connection.withLock { $0 = connection }
        if connection != 0, let port { IONotificationPortSetDispatchQueue(port, queue) }
    }

    deinit {
        if notifier != 0 { _ = IODeregisterForSystemPower(&notifier) }
        if let port { IONotificationPortDestroy(port) }
        // The observer owns the unretained callback context. Drain previously
        // enqueued callbacks before closing its connection and releasing it.
        queue.sync {}
        let root = signal.connection.withLock { $0 }
        if root != 0 { _ = IOServiceClose(root) }
    }
}
#endif
