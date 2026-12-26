import Foundation
import CSQLite
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct StoreFailure: Error, Sendable, CustomStringConvertible {
    public let code: Int32
    public var description: String { "SQLite \(code) · \(String(cString: sqlite3_errstr(code)))" }
}

enum Value: Equatable {
    case text(String), data(Data), int(Int64), null
    static func id(_ id: UUID?) -> Self { id.map { .text($0.uuidString) } ?? .null }
    var data: Data? { if case .data(let d) = self { return d }; return nil }
    var text: String? { if case .text(let s) = self { return s }; return nil }
    var int: Int64? { if case .int(let i) = self { return i }; return nil }
    var uuid: UUID? { text.flatMap(UUID.init(uuidString:)) }
}

/// Isolated to a single Library. Never expose a pointer, SQL or a file handle outside LifeCore.
final class Database {
    private let handle: OpaquePointer
    private var closed = false
    private var statements: [String: OpaquePointer] = [:]

    init(url: URL, readOnly: Bool = false) throws {
        guard url.isFileURL, !url.path.contains("\0") else { throw LibraryError.malformed }
        var db: OpaquePointer?
        let flags = (readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)) | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        // macOS exposes temporary and container parents through /var and /tmp aliases.
        // Resolve only the directory selected by the trusted host, never the database file itself.
        // Foundation on Darwin can contract /private/var back to /var. Feed SQLite a physical
        // POSIX parent and never resolve the final component (SQLITE_OPEN_NOFOLLOW).
        guard let parent = realpath(url.deletingLastPathComponent().path, nil) else {
            throw StoreFailure(code: SQLITE_CANTOPEN)
        }
        defer { free(parent) }
        let path = String(cString: parent) + "/" + url.lastPathComponent
        let result = sqlite3_open_v2(path, &db, flags, nil)
        guard result == SQLITE_OK, let db else {
            sqlite3_close_v2(db)
            throw StoreFailure(code: result)
        }
        self.handle = db
        sqlite3_busy_timeout(db, 5000)
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 300 * 1024 * 1024)
        try script("PRAGMA trusted_schema=OFF; PRAGMA foreign_keys=ON; PRAGMA temp_store=MEMORY;")
    }

    deinit {
        if !closed {
            for stmt in statements.values { sqlite3_finalize(stmt) }
            sqlite3_close_v2(handle)
        }
    }

    /// Only called for a private, fully validated staging store. No WAL or open file
    /// descriptor may follow the database across its one-time name change.
    func finishStaging() throws {
        guard try scalar("PRAGMA wal_checkpoint(TRUNCATE)")?.int == 0,
              try scalar("PRAGMA journal_mode=DELETE")?.text == "delete" else { throw LibraryError.corrupt }
        for statement in statements.values { sqlite3_finalize(statement) }
        statements.removeAll()
        let rc = sqlite3_close(handle)
        guard rc == SQLITE_OK else { throw StoreFailure(code: rc) }
        closed = true
    }

    func script(_ sql: String) throws {
        guard !closed else { throw LibraryError.unavailable }
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw StoreFailure(code: code) }
    }

    func each(_ sql: String, _ bindings: [Value] = [], _ consume: ([Value]) throws -> Void) throws {
        guard !closed else { throw LibraryError.unavailable }
        let statement: OpaquePointer
        if let cached = statements.removeValue(forKey: sql) {
            statement = cached
        } else {
            var prepared: OpaquePointer?
            let code = sqlite3_prepare_v2(handle, sql, -1, &prepared, nil)
            guard code == SQLITE_OK, let prepared else { throw StoreFailure(code: code) }
            statement = prepared
        }
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            if statements.count < 96, statements[sql] == nil { statements[sql] = statement }
            else { sqlite3_finalize(statement) }
        }
        guard bindings.count == sqlite3_bind_parameter_count(statement) else { throw LibraryError.invalidCommand }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bindings.enumerated() {
            let i = Int32(index + 1)
            let rc: Int32
            switch value {
            case .null: rc = sqlite3_bind_null(statement, i)
            case .text(let text):
                rc = text.withCString { sqlite3_bind_text64(statement, i, $0, UInt64(text.utf8.count), copy, UInt8(SQLITE_UTF8)) }
            case .data(let data):
                if data.isEmpty { rc = sqlite3_bind_zeroblob(statement, i, 0) }
                else {
                    rc = data.withUnsafeBytes { sqlite3_bind_blob64(statement, i, $0.baseAddress, UInt64(data.count), copy) }
                }
            case .int(let n): rc = sqlite3_bind_int64(statement, i, n)
            }
            guard rc == SQLITE_OK else { throw StoreFailure(code: rc) }
        }
        while true {
            try Task.checkCancellation()
            let rc = sqlite3_step(statement)
            if rc == SQLITE_DONE { return }
            guard rc == SQLITE_ROW else { throw StoreFailure(code: sqlite3_extended_errcode(handle)) }
            let values: [Value] = try (0..<sqlite3_column_count(statement)).map { i in
                switch sqlite3_column_type(statement, i) {
                case SQLITE_INTEGER: return .int(sqlite3_column_int64(statement, i))
                case SQLITE_NULL: return .null
                case SQLITE_BLOB:
                    let n = Int(sqlite3_column_bytes(statement, i))
                    if n == 0 { return .data(Data()) }
                    guard let p = sqlite3_column_blob(statement, i) else { throw LibraryError.corrupt }
                    return .data(Data(bytes: p, count: n))
                case SQLITE_TEXT:
                    let n = Int(sqlite3_column_bytes(statement, i))
                    guard let p = sqlite3_column_text(statement, i),
                        let text = String(bytes: UnsafeBufferPointer(start: p, count: n), encoding: .utf8)
                    else { throw LibraryError.corrupt }
                    return .text(text)
                default: throw LibraryError.corrupt
                }
            }
            try consume(values)
        }
    }

    @discardableResult
    func run(_ sql: String, _ bindings: [Value] = []) throws -> [[Value]] {
        var result = [[Value]]()
        try each(sql, bindings) { result.append($0) }
        return result
    }

    func scalar(_ sql: String, _ bindings: [Value] = []) throws -> Value? {
        try run(sql, bindings).first?.first
    }

    func transaction<T>(write: Bool = false, _ body: () throws -> T) throws -> T {
        guard !closed else { throw LibraryError.unavailable }
        // Library actor isolation prevents interleaving. Nested synchronous readers share the outer snapshot.
        if !write, sqlite3_get_autocommit(handle) == 0 { return try body() }
        try script(write ? "BEGIN IMMEDIATE" : "BEGIN")
        do {
            let value = try body()
            try Task.checkCancellation()
            try script("COMMIT")
            return value
        } catch {
            try? script("ROLLBACK")
            throw error
        }
    }

    func prepare(library: UUID?) throws -> UUID {
        let version = try scalar("PRAGMA user_version")?.int
        guard version == 0 || version == 1 || version == 2 || version == 3 else { throw LibraryError.unsupportedSchema }
        if version == 0, try scalar("SELECT count(*) FROM sqlite_schema")?.int != 0 {
            throw LibraryError.unsupportedSchema
        }
        if version != 0, try scalar("PRAGMA application_id")?.int != 0x4c494645 {
            throw LibraryError.unsupportedSchema
        }
        guard try scalar("PRAGMA journal_mode=WAL")?.text == "wal" else { throw LibraryError.unavailable }
        try script("PRAGMA synchronous=FULL;")
        return try transaction(write: true) {
            if try scalar("PRAGMA user_version")?.int == 0 {
                try script(Self.schema)
                try run("INSERT INTO metadata VALUES ('library', ?)", [.id(library ?? UUID())])
            }
            if try scalar("PRAGMA user_version")?.int == 1 {
                // These are derived indexes only. A failure rolls back the version marker as well.
                try script("""
                    CREATE INDEX bySourceID ON edges(src,object);
                    CREATE INDEX byTargetID ON edges(dst,object);
                    PRAGMA user_version=2;
                    """)
            }
            if try scalar("PRAGMA user_version")?.int == 2 {
                try script("""
                    CREATE INDEX IF NOT EXISTS byTime ON heads(hidden,occurred,object);
                    CREATE INDEX IF NOT EXISTS byTypeTime ON heads(hidden,kind,occurred,object);
                    CREATE VIRTUAL TABLE IF NOT EXISTS glyphs USING fts5(tokens);
                    DELETE FROM glyphs;
                    """)
                try each("SELECT id,body FROM docs") { row in
                    guard let body = row[1].text else { throw LibraryError.corrupt }
                    let tokens = Library.glyphs(body)
                    if !tokens.isEmpty {
                        try run("INSERT INTO glyphs(rowid,tokens) VALUES(?,?)", [row[0], .text(tokens)])
                    }
                }
                try script("PRAGMA user_version=3")
            }
            guard let id = try scalar("SELECT value FROM metadata WHERE key='library'")?.uuid,
                library == nil || library == id else { throw LibraryError.wrongLibrary }
            return id
        }
    }

    static let schema = """
    PRAGMA application_id=0x4c494645;
    PRAGMA user_version=1;
    CREATE TABLE metadata(key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
    CREATE TABLE originals(hash TEXT PRIMARY KEY, bytes BLOB NOT NULL) WITHOUT ROWID;
    CREATE TABLE revisions(
      seq INTEGER PRIMARY KEY, rev TEXT NOT NULL UNIQUE, object TEXT NOT NULL,
      previous TEXT REFERENCES revisions(rev), at INTEGER NOT NULL,
      original TEXT REFERENCES originals(hash), snapshot BLOB NOT NULL, checksum TEXT NOT NULL
    );
    CREATE INDEX history ON revisions(object,seq DESC);
    CREATE INDEX byOriginal ON revisions(original) WHERE original IS NOT NULL;
    CREATE TABLE receipts(id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, versions BLOB NOT NULL) WITHOUT ROWID;
    CREATE TABLE heads(
      object TEXT PRIMARY KEY, rev TEXT NOT NULL REFERENCES revisions(rev), kind TEXT NOT NULL,
      space TEXT NOT NULL, seq INTEGER NOT NULL, occurred INTEGER, hidden INTEGER NOT NULL
    ) WITHOUT ROWID;
    CREATE INDEX recent ON heads(hidden,seq DESC);
    CREATE INDEX byType ON heads(hidden,kind,seq DESC);
    CREATE INDEX timeline ON heads(occurred,object);
    CREATE TABLE edges(
      object TEXT PRIMARY KEY, src TEXT NOT NULL, dst TEXT NOT NULL, kind TEXT NOT NULL
    ) WITHOUT ROWID;
    CREATE INDEX outgoing ON edges(src,kind,object);
    CREATE INDEX incoming ON edges(dst,kind,object);
    CREATE TABLE dependencies(
      source TEXT NOT NULL, target TEXT NOT NULL, fragment TEXT NOT NULL,
      PRIMARY KEY(target,fragment,source)
    ) WITHOUT ROWID;
    CREATE INDEX bySource ON dependencies(source);
    CREATE TABLE docs(
      id INTEGER PRIMARY KEY, object TEXT NOT NULL, fragment TEXT, body TEXT NOT NULL
    );
    CREATE INDEX byObject ON docs(object);
    CREATE VIRTUAL TABLE terms USING fts5(body, tokenize='trigram');
    """
}
