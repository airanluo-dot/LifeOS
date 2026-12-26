import Foundation
import LifeCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

private func folder(_ id: UUID) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("LifeOS-Durability-\(id)")
}

private let testRequest = UUID(uuidString: "27DCB6CD-035A-4333-BB5C-932CE4DCC6B2")!
private let testInsert = Change.create(id: UUID(uuidString: "DB31D8BA-C8A9-4208-AD33-A3259A886A59")!,
                                       kind: "note", content: Content(title: "Pending", text: "Uncommitted"))

func interruptedChild() async throws {
    guard let token = ProcessInfo.processInfo.environment["LIFEOS_CRASH_TEST"],
        let uuid = UUID(uuidString: token) else { throw ToolFailure.usage }
    let path = folder(uuid)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    let store = try Library(at: path.appendingPathComponent("test.sqlite"))
    try await store.commit([.create(kind: "note", content: Content(title: "Before"))], reason: "baseline")
    try await store.commit([testInsert], reason: "test", request: testRequest, beforeCommit: {
        _ = kill(getpid(), SIGKILL)
        throw ToolFailure.assertion("unexpected continuation")
    })
}

func crashTest() async throws {
    let token = UUID()
    let path = folder(token)
    defer { try? FileManager.default.removeItem(at: path) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    var env = ProcessInfo.processInfo.environment
    env["LIFEOS_CRASH_TEST"] = token.uuidString
    process.environment = env
    process.arguments = ["--isolated-child"]
    try process.run()
    process.waitUntilExit()
    try require(process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL,
                "worker must stop inside the transaction")
    let store = try Library(at: path.appendingPathComponent("test.sqlite"))
    try require(try await store.list().map(\.content.title) == ["Before"], "rollback")
    let retried = try await store.commit([testInsert], reason: "test", request: testRequest)
    let replayed = try await store.commit([testInsert], reason: "test", request: testRequest)
    try require(retried == replayed, "replay")
    let check = try await store.check()
    try require(check.issueCount == 0 && check.revisions == 2, "recovery")
    try json(["termination": "SIGKILL before COMMIT", "afterRecovery": "baseline only",
              "afterTwoRetries": "one additional revision", "integrity": "ok"])
}

private func timed<T: Sendable>(_ operation: () async throws -> T) async rethrows -> Double {
    let start = DispatchTime.now().uptimeNanoseconds
    _ = try await operation()
    return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
}

func benchmark(objects: Int, saving destination: URL? = nil) async throws {
    func milestone(_ message: String) {
        FileHandle.standardError.write(Data(("\(Date()) " + message + "\n").utf8))
    }
    milestone("Starting synthetic library")
    let path = destination ?? folder(UUID())
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
    defer { if destination == nil { try? FileManager.default.removeItem(at: path) } }
    let file = path.appendingPathComponent("source.sqlite")
    let db = try Library(at: file)
    let base = Int64(1_600_000_000_000)
    let start = DispatchTime.now().uptimeNanoseconds
    var refs = [Reference]()
    for index in stride(from: 0, to: objects, by: 250) {
        let items: [Change] = (index..<min(index + 250, objects)).map { n in
            let region = Fragment(quote: "先试两周", anchor: .media(startMS: 75000, endMS: 80000, track: "a"))
            return .create(kind: "note", space: n % 19 == 0 ? .restricted : .study, content:
                Content(title: "Entry \(n)", text: "study-journal-key-\(n)", fragments: [region],
                        occurredMS: base + Int64(n % 3000) * 86_400_000))
        }
        refs += try await db.commit(items, reason: "synthetic").map(\.ref)
    }
    for index in stride(from: 0, to: objects, by: 50) {
        if index % 10000 == 0 { milestone("Building edges \(index * 10) / \(objects * 10)") }
        var edges = [Change]()
        for n in index..<min(index + 50, objects) {
            for offset in 1...10 {
                let to = offset == 10 ? 0 : (n + offset) % objects
                let edge = Edge(from: refs[n], to: refs[to], kind: offset == 1 ? "cites" : "topic")
                edges.append(.create(kind: "relation", content: Content(title: "Reference", edge: edge)))
            }
        }
        try await db.commit(edges, reason: "edges")
    }
    let populate = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    milestone("Measuring interactive operations")
    var report = try await interactive(db, refs: refs)
    let snapshot = path.appendingPathComponent("portable")
    milestone("Export")
    let exportMS = try await timed { try await db.export(to: snapshot) }
    milestone("Restore")
    let before = DispatchTime.now().uptimeNanoseconds
    let copy = try await Library.restore(from: snapshot, to: path.appendingPathComponent("restored.sqlite"))
    let restoreMS = Double(DispatchTime.now().uptimeNanoseconds - before) / 1_000_000
    milestone("Rebuild indexes")
    let rebuildMS = try await timed { try await copy.rebuild() }
    milestone("Check all records and references")
    let checkStart = DispatchTime.now().uptimeNanoseconds
    let validation = try await copy.check()
    report["checkMS"] = Double(DispatchTime.now().uptimeNanoseconds - checkStart) / 1_000_000
    try require(validation.issueCount == 0, "benchmark integrity")
    report["importMS"] = populate
    report["exportMS"] = exportMS
    report["restoreMS"] = restoreMS
    report["rebuildMS"] = rebuildMS
    try finish(report: report, file: file)
}

private func interactive(_ db: Library, refs: [Reference]) async throws -> [String: Double] {
    let objects = refs.count
    var times: [String: [Double]] = [:]
    for i in 0...100 {
        let n = (i*73+1) % (objects - 1) + 1
        let ref = refs[n]
        times["lookup", default: []].append(try await timed { try await db.read(ref) })
        times["neighbors", default: []].append(try await timed { try await db.neighbors(ref) })
        times["hubPage", default: []].append(try await timed {
            let page = try await db.explore(GraphQuery(start: refs[0], direction: .incoming, maxDepth: 1))
            if let next = page.cursor { await db.cancelExploration(next) }
        })
        times["timeline", default: []].append(try await timed { try await db.list(kind: "note", timeline: true) })
        times["search", default: []].append(try await timed { try await db.search("先试两周") })
        times["searchShort", default: []].append(try await timed { try await db.search("两周") })
        times["searchUnique", default: []].append(try await timed { try await db.search("study-journal-key-\(n)") })
    }
    var report = [String: Double]()
    for (name, values) in times {
        let ordered = values.dropFirst().sorted()
        report[name + ".first"] = values[0]
        report[name + ".p50"] = ordered[49]
        report[name + ".p95"] = ordered[94]
    }
    report["objects"] = Double(objects)
    report["edges"] = Double(objects * 10)
    report["samples"] = 100
    return report
}

func profileMigration(at file: URL) async throws {
    // The caller supplies a disposable, closed SQLite backup of the benchmark generator.
    let reader = try Library(inspecting: file)
    let head = try await reader.changes(after: 0, limit: 1)
    try require(head.first?.1.content.text == "study-journal-key-0" && head.first?.1.reason == "synthetic",
                "profile-migration requires a synthetic benchmark database")
    var refs: [Reference] = []
    var position: Int64 = 0
    outer: while true {
        let group = try await reader.changes(after: position, limit: 500)
        guard !group.isEmpty else { break }
        for (sequence, record) in group {
            if record.kind == "relation" { break outer }
            try require(record.kind == "note" && record.content.text == "study-journal-key-\(refs.count)",
                        "unexpected source")
            refs.append(record.ref)
            position = sequence
        }
    }
    try require(refs.count > 1, "missing benchmark objects")
    let before = DispatchTime.now().uptimeNanoseconds
    let store = try Library(at: file)
    let migrateMS = Double(DispatchTime.now().uptimeNanoseconds - before) / 1_000_000
    var report = try await interactive(store, refs: refs)
    report["migrationMS"] = migrateMS
    let hits = try await store.search("两周")
    try require(hits.count == min(50, refs.count) && hits.allSatisfy { $0.text == "先试两周" && $0.ref.fragment != nil },
                "short query results")
    try finish(report: report, file: file)
}

private func finish(report initial: [String: Double], file: URL) throws {
    var report = initial
    report["bytesIncludingWAL"] = ["", "-wal", "-shm"].reduce(0) { result, suffix in
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path + suffix)[.size]) as? NSNumber
        return result + (size?.doubleValue ?? 0)
    }
    var usage = rusage()
    #if os(Linux)
    getrusage(RUSAGE_SELF.rawValue, &usage)
    report["peakRSSBytes"] = Double(usage.ru_maxrss) * 1024
    #else
    getrusage(RUSAGE_SELF, &usage)
    report["peakRSSBytes"] = Double(usage.ru_maxrss)
    #endif
    try json(report)
}
