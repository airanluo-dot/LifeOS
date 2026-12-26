import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct ArchiveSummary: Sendable, Equatable, Codable {
    public let library: UUID
    public let versions: Int
    public let files: Int
    public let bytes: Int64
    let subset: Bool?
    public var partial: Bool { subset ?? false }
}

public struct ExportPreview: Sendable {
    public let requested: Set<UUID>
    public let missingDependencies: Set<UUID>
    public let versions: Int
    public let originals: Set<String>
}

private struct Archive: Codable {
    let format: String
    let version: Int
    let library: UUID
    let partial: Bool
    let versions: Int
    let records: [String]
    let receipts: [String]
    let originals: [String: Int]
    var summary: ArchiveSummary {
        ArchiveSummary(library: library, versions: versions, files: originals.count,
                       bytes: originals.values.reduce(Int64(0)) { $0 + Int64($1) }, subset: partial ? true : nil)
    }
}

private struct Receipt: Codable {
    let id: UUID
    let fingerprint: String
    let versions: [Reference]
}

/// Flat, content-addressed file names. Refuse symlinks, FIFOs, oversized and nonregular files.
private struct ArchiveReader {
    let folder: URL
    func load(_ name: String, limit: Int, hash: String? = nil) throws -> Data {
        try Task.checkCancellation()
        guard folder.isFileURL, !name.contains("/"), !name.contains("\0") else { throw LibraryError.malformed }
        let path = folder.appendingPathComponent(name).path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw LibraryError.offline }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
            info.st_size >= 0, info.st_size <= limit else { throw LibraryError.tooLarge }
        var data = Data()
        while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty {
            try Task.checkCancellation()
            data.append(chunk)
            guard data.count <= limit else { throw LibraryError.tooLarge }
        }
        guard data.count == info.st_size, hash == nil || digest(data) == hash else { throw LibraryError.corrupt }
        return data
    }

    /// Unknown domain fields must live in the fields map or opaque payload. Fail before a future
    /// core shape can be silently discarded by Swift's otherwise permissive Codable decoder.
    func strictDecode<T: Codable>(_ type: T.Type, from data: Data) throws -> T {
        let value = try JSONDecoder().decode(type, from: data)
        let canonical = try encode(value)
        if canonical != data {
            guard let original = try JSONSerialization.jsonObject(with: data) as? NSDictionary,
                  let roundTrip = try JSONSerialization.jsonObject(with: canonical) as? NSDictionary,
                  original == roundTrip else { throw LibraryError.unsupportedVersion }
        }
        return value
    }

    func manifest() throws -> Archive {
        let data = try load("manifest.json", limit: 64 * 1024 * 1024)
        let m = try strictDecode(Archive.self, from: data)
        guard m.format == "org.lifeos.archive", m.version == 1 else { throw LibraryError.unsupportedVersion }
        guard m.versions >= 0, m.originals.values.allSatisfy({ (0...268_435_456).contains($0) }),
            m.originals.keys.allSatisfy(Library.validHash), m.records.allSatisfy(Library.validHash),
            m.receipts.allSatisfy(Library.validHash) else { throw LibraryError.corrupt }
        return m
    }

    func lines<T: Codable>(_ type: T.Type, chunks: [String], _ action: (T) throws -> Void) throws {
        for hash in chunks {
            let data = try load(hash + ".jsonl", limit: 32 * 1024 * 1024 + 1, hash: hash)
            guard data.last == 10 else { throw LibraryError.corrupt }
            for line in data.dropLast().split(separator: 10, omittingEmptySubsequences: false) {
                try Task.checkCancellation()
                guard !line.isEmpty else { throw LibraryError.corrupt }
                try action(strictDecode(type, from: Data(line)))
            }
        }
    }
}

private struct ChunkWriter {
    let directory: URL
    var hashes: [String] = []
    var buffer = Data()

    mutating func add(_ data: Data) throws {
        guard data.count <= 32 * 1024 * 1024 else { throw LibraryError.tooLarge }
        if buffer.count + data.count + 1 > 4 * 1024 * 1024 { try flush() }
        buffer.append(data)
        buffer.append(10)
    }

    mutating func flush() throws {
        guard !buffer.isEmpty else { return }
        let hash = digest(buffer)
        try buffer.write(to: directory.appendingPathComponent(hash + ".jsonl"), options: .withoutOverwriting)
        hashes.append(hash)
        buffer.removeAll(keepingCapacity: true)
    }
}

extension Library {
    public static func preview(from directory: URL) throws -> ArchiveSummary {
        try ArchiveReader(folder: directory).manifest().summary
    }

    public func previewExport(objects: Set<UUID>) throws -> ExportPreview {
        try db.transaction { try previewObjects(objects) }
    }

    private func previewObjects(_ objects: Set<UUID>) throws -> ExportPreview {
        var missing = Set<UUID>(), originals = Set<String>(), count = 0
        for object in objects {
            let before = count
            try derivationSources(of: object) { relation, source in
                if !objects.contains(relation) { missing.insert(relation) }
                if !objects.contains(source.object) { missing.insert(source.object) }
            }
            try db.each("SELECT snapshot,checksum FROM revisions WHERE object=?", [.id(object)]) { row in
                let record = try Self.decode(row)
                for link in try record.archiveTargets() where !objects.contains(link.object) { missing.insert(link.object) }
                if let hash = record.content.original { originals.insert(hash) }
                count += 1
            }
            guard count > before else { throw LibraryError.unavailable }
        }
        return ExportPreview(requested: objects, missingDependencies: missing, versions: count, originals: originals)
    }

    /// Selecting an object includes its full history. Never broaden a selection to make dependencies fit.
    public func export(to directory: URL, objects: Set<UUID>? = nil) throws {
        let fm = FileManager.default
        guard directory.isFileURL, !fm.fileExists(atPath: directory.path) else { throw LibraryError.destinationExists }
        let temp = directory.deletingLastPathComponent().appendingPathComponent(".lifeos-export-" + UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temp) }
        try db.transaction {
            if let objects {
                guard !objects.isEmpty, try previewObjects(objects).missingDependencies.isEmpty else {
                    throw LibraryError.invalidLink
                }
            }
            var records = ChunkWriter(directory: temp), receipts = ChunkWriter(directory: temp)
            var originals = [String: Int](), versions = 0
            try db.each("SELECT snapshot,checksum FROM revisions ORDER BY seq") { row in
                let record = try Self.decode(row)
                if let objects, !objects.contains(record.id) { return }
                guard let data = row[0].data else { throw LibraryError.corrupt }
                try records.add(data)
                versions += 1
                if let hash = record.content.original, originals[hash] == nil {
                    guard Self.validHash(hash),
                        let bytes = try db.scalar("SELECT bytes FROM originals WHERE hash=?", [.text(hash)])?.data,
                        digest(bytes) == hash else { throw LibraryError.corrupt }
                    try bytes.write(to: temp.appendingPathComponent(hash + ".bin"), options: .withoutOverwriting)
                    originals[hash] = bytes.count
                }
            }
            try db.each("SELECT id,fingerprint,versions FROM receipts ORDER BY id") { row in
                guard let id = row[0].uuid, let fingerprint = row[1].text, let bytes = row[2].data else {
                    throw LibraryError.corrupt
                }
                let refs = try JSONDecoder().decode([Reference].self, from: bytes)
                if let objects, !refs.allSatisfy({ objects.contains($0.object) }) { return }
                try receipts.add(encode(Receipt(id: id, fingerprint: fingerprint, versions: refs)))
            }
            try records.flush()
            try receipts.flush()
            let inheritedPartial = try db.scalar("SELECT value FROM metadata WHERE key='partial'") != nil
            let manifest = Archive(format: "org.lifeos.archive", version: 1, library: id, partial: objects != nil || inheritedPartial,
                                   versions: versions, records: records.hashes, receipts: receipts.hashes, originals: originals)
            let data = try encode(manifest)
            guard data.count <= 64 * 1024 * 1024 else { throw LibraryError.tooLarge }
            try data.write(to: temp.appendingPathComponent("manifest.json"), options: .withoutOverwriting)
        }
        try Task.checkCancellation()
        try fm.moveItem(at: temp, to: directory)
    }

    public static func restore(from directory: URL, to url: URL) async throws -> Library {
        let reader = ArchiveReader(folder: directory)
        let manifest = try reader.manifest()
        let fm = FileManager.default
        guard url.isFileURL, ["", "-wal", "-shm", "-journal"].allSatisfy({ !fm.fileExists(atPath: url.path + $0) })
        else { throw LibraryError.destinationExists }
        let staging = url.deletingLastPathComponent().appendingPathComponent(".lifeos-restore-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let file = staging.appendingPathComponent("Library.sqlite")
        do {
            let library = try Library(at: file, restoring: manifest.library)
            try await library.ingest(reader, manifest)
        }
        try Task.checkCancellation()
        return try publishStagingFile(file, to: url)
    }

    private func ingest(_ reader: ArchiveReader, _ m: Archive) throws {
        try db.transaction(write: true) {
            for (hash, size) in m.originals {
                let data = try reader.load(hash + ".bin", limit: size, hash: hash)
                guard data.count == size else { throw LibraryError.corrupt }
                try db.run("INSERT INTO originals VALUES(?,?)", [.text(hash), .data(data)])
            }
            var versions = 0, originals = Set<String>()
            try reader.lines(Record.self, chunks: m.records) { record in
                try append(record)
                if let hash = record.content.original { originals.insert(hash) }
                versions += 1
            }
            _ = try folderHierarchy()
            guard versions == m.versions, originals == Set(m.originals.keys) else { throw LibraryError.corrupt }
            try db.run("INSERT INTO metadata(key,value) VALUES('restored','true')")
            if m.partial { try db.run("INSERT INTO metadata(key,value) VALUES('partial','true')") }
            var receipted = Set<UUID>()
            try reader.lines(Receipt.self, chunks: m.receipts) { receipt in
                guard Self.validHash(receipt.fingerprint), !receipt.versions.isEmpty else { throw LibraryError.corrupt }
                for ref in receipt.versions {
                    guard let rev = ref.revision, ref.fragment == nil, receipted.insert(rev).inserted else { throw LibraryError.corrupt }
                    _ = try fetch(ref)
                }
                try db.run("INSERT INTO receipts VALUES(?,?,?)",
                           [.id(receipt.id), .text(receipt.fingerprint), .data(try encode(receipt.versions))])
            }
            guard m.partial || receipted.count == versions else { throw LibraryError.corrupt }
            guard try db.scalar("PRAGMA quick_check")?.text == "ok", try db.run("PRAGMA foreign_key_check").isEmpty
            else { throw LibraryError.corrupt }
        }
        try db.finishStaging()
    }

    static func publishStagingFile(_ file: URL, to url: URL) throws -> Library {
        let fm = FileManager.default
        guard ["", "-wal", "-shm", "-journal"].allSatisfy({ !fm.fileExists(atPath: url.path + $0) })
        else { throw LibraryError.destinationExists }
        #if os(macOS)
        // Darwin SQLite rejects aliases to the same database inode. Use the exclusive rename primitive.
        guard renamex_np(file.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw LibraryError.destinationExists }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        #else
        try fm.linkItem(at: file, to: url)
        try fm.removeItem(at: file)
        #endif
        return try Library(at: url)
    }
}
