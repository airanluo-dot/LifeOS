import Foundation
import CSQLite
#if canImport(CryptoKit)
import CryptoKit
import Darwin
#else
import Glibc
#endif

public enum BackupError: Error, Sendable {
    case passwordLength, invalidOrUnauthenticated, unsupportedFormat, invalidTarget
}

private struct BackupIndex: Codable {
    struct Entry: Codable {
        let name: String
        let size: Int
    }
    let summary: ArchiveSummary
    let entries: [Entry]

    func validate() throws {
        guard summary.files >= 0, summary.versions >= 0, summary.bytes >= 0,
            entries.contains(where: { $0.name == "manifest.json" }),
            entries.count == Set(entries.map(\.name)).count else { throw LibraryError.malformed }
        for entry in entries {
            let ext = (entry.name as NSString).pathExtension
            guard entry.name == "manifest.json" ||
                (["bin", "jsonl"].contains(ext) && Library.validHash(String(entry.name.dropLast(ext.count + 1)))),
                (0...268_435_456).contains(entry.size) else { throw LibraryError.malformed }
        }
    }
}

private struct Vault {
    static let magic = Data("LIFEBK01".utf8)
    static let chunk = 1_048_576
    static let indexLimit = 64 * 1024 * 1024
    let key: [UInt8]
    private var counter: UInt64 = 0

    init(password: String, salt: [UInt8]) throws {
        guard (12...4096).contains(password.utf8.count) else { throw BackupError.passwordLength }
        guard salt.count == 32 else { throw BackupError.invalidOrUnauthenticated }
        var bytes = [UInt8](repeating: 0, count: 32)
        let secret = Array(password.utf8)
        guard life_derive(secret, secret.count, salt, &bytes) == 1 else { throw BackupError.invalidOrUnauthenticated }
        key = bytes
    }

    /// Each archive has an independent 256-bit random salt. Index and payload share one monotonically
    /// increasing nonce sequence. Expected ciphertext length, entry order and count come from the sealed index.
    mutating func crypt(_ data: Data, sealing: Bool) throws -> Data {
        guard counter < UInt64(UInt32.max), data.count <= Self.indexLimit + 16,
            data.count > (sealing ? 0 : 16) else { throw BackupError.invalidOrUnauthenticated }
        let nonce = [UInt8](repeating: 0, count: 4) + withUnsafeBytes(of: counter.bigEndian) { Array($0) }
        counter += 1
        #if canImport(CryptoKit)
        let k = SymmetricKey(data: Data(key))
        let iv = try AES.GCM.Nonce(data: Data(nonce))
        if sealing {
            let result = try AES.GCM.seal(data, using: k, nonce: iv)
            return result.ciphertext + result.tag
        }
        let box = try AES.GCM.SealedBox(nonce: iv, ciphertext: data.dropLast(16), tag: data.suffix(16))
        guard let plain = try? AES.GCM.open(box, using: k) else { throw BackupError.invalidOrUnauthenticated }
        return plain
        #else
        let length = sealing ? data.count : data.count - 16
        var output = [UInt8](repeating: 0, count: length + 16)
        var tag = sealing ? [UInt8](repeating: 0, count: 16) : Array(data.suffix(16))
        let ok = data.withUnsafeBytes { buffer in
            life_gcm(sealing ? 1 : 0, key, nonce, buffer.bindMemory(to: UInt8.self).baseAddress,
                     Int32(length), &output, &tag)
        }
        guard ok == 1 else { throw BackupError.invalidOrUnauthenticated }
        if sealing { output.replaceSubrange(length..., with: tag) }
        return Data(output.prefix(sealing ? length + 16 : length))
        #endif
    }

    static func read(_ file: FileHandle, count: Int) throws -> Data {
        var data = Data()
        while data.count < count {
            try Task.checkCancellation()
            guard let next = try file.read(upToCount: count - data.count), !next.isEmpty
            else { throw BackupError.invalidOrUnauthenticated }
            data.append(next)
        }
        return data
    }

    static func newFile(_ url: URL) throws -> FileHandle {
        guard url.isFileURL else { throw BackupError.invalidTarget }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw BackupError.invalidTarget }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func scratch() throws -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("LifeOS-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return dir
    }

    static func openBackup(_ url: URL, password: String, extractingTo folder: URL? = nil) throws -> ArchiveSummary {
        guard url.isFileURL else { throw BackupError.invalidTarget }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw LibraryError.offline }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
            try read(file, count: 8) == magic else { throw BackupError.unsupportedFormat }
        var vault = try Vault(password: password, salt: Array(read(file, count: 32)))
        let size = try read(file, count: 4).reduce(0) { ($0 << 8) + Int($1) }
        guard (17...(indexLimit + 16)).contains(size) else { throw BackupError.invalidOrUnauthenticated }
        let data = try vault.crypt(read(file, count: size), sealing: false)
        let index = try JSONDecoder().decode(BackupIndex.self, from: data)
        try index.validate()
        var expected = Int64(44 + size)
        for entry in index.entries { expected += Int64(entry.size + 16 * ((entry.size + chunk - 1) / chunk)) }
        guard expected == info.st_size else { throw BackupError.invalidOrUnauthenticated }
        guard let folder else { return index.summary }
        for entry in index.entries {
            let output = try newFile(folder.appendingPathComponent(entry.name))
            defer { try? output.close() }
            var remaining = entry.size
            while remaining > 0 {
                let length = min(remaining, chunk)
                let plain = try vault.crypt(read(file, count: length + 16), sealing: false)
                try output.write(contentsOf: plain)
                remaining -= length
            }
        }
        guard try Library.preview(from: folder) == index.summary else { throw LibraryError.corrupt }
        return index.summary
    }
}

extension Library {
    /// Produces an authenticated private backup. Credentials and live grants are not part of a portable snapshot.
    public func backup(to url: URL, password: String) throws {
        let fm = FileManager.default
        let salt = (0..<32).map { _ in UInt8.random(in: .min ... .max) }
        var vault = try Vault(password: password, salt: salt)
        let temp = try Vault.scratch()
        defer { try? fm.removeItem(at: temp) }
        let folder = temp.appendingPathComponent("archive")
        try export(to: folder)
        let entries = try fm.contentsOfDirectory(atPath: folder.path).sorted().map { name in
            let path = folder.appendingPathComponent(name)
            guard let size = try path.resourceValues(forKeys: [.fileSizeKey]).fileSize else { throw LibraryError.offline }
            return BackupIndex.Entry(name: name, size: size)
        }
        let index = BackupIndex(summary: try Self.preview(from: folder), entries: entries)
        try index.validate()
        let bytes = try encode(index)
        guard bytes.count <= Vault.indexLimit else { throw LibraryError.tooLarge }
        let header = try vault.crypt(bytes, sealing: true)
        let output = try Vault.newFile(url)
        do {
            try output.write(contentsOf: Vault.magic + Data(salt))
            try output.write(contentsOf: withUnsafeBytes(of: UInt32(header.count).bigEndian) { Data($0) })
            try output.write(contentsOf: header)
            for entry in entries {
                let file = try FileHandle(forReadingFrom: folder.appendingPathComponent(entry.name))
                defer { try? file.close() }
                var remaining = entry.size
                while remaining > 0 {
                    let length = min(remaining, Vault.chunk)
                    try output.write(contentsOf: vault.crypt(Vault.read(file, count: length), sealing: true))
                    remaining -= length
                }
            }
            try output.synchronize()
            try output.close()
        } catch {
            try? output.close()
            try? fm.removeItem(at: url)
            throw error
        }
    }

    /// Authenticates only the encrypted inventory and verifies the expected file size.
    public static func previewBackup(from url: URL, password: String) throws -> ArchiveSummary {
        try Vault.openBackup(url, password: password)
    }

    public static func restoreBackup(from url: URL, password: String, to destination: URL) async throws -> Library {
        let temp = try Vault.scratch()
        defer { try? FileManager.default.removeItem(at: temp) }
        _ = try Vault.openBackup(url, password: password, extractingTo: temp)
        return try await restore(from: temp, to: destination)
    }
}
