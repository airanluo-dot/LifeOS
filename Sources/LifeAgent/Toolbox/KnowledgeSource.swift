import Foundation
import LifeCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum KnowledgeError: String, Error, Sendable {
    case invalidSource, invalidDocument, limit, unreadable, stalePreview, noSelection
    case conflict, damagedBinding, invalidRepositoryResponse, incompleteTree, unavailable
}

/// Public, credential-free, read-only GitHub source. A branch name is resolved
/// once, then the immutable commit tree and its blobs are fetched by object ID.
public struct GitHubSource: Sendable, Equatable, Codable {
    public let owner: String
    public let repository: String
    public let ref: String
    public let subdirectory: String

    public init(owner: String, repository: String, ref: String, subdirectory: String = "") throws {
        self.owner = owner
        self.repository = repository
        self.ref = ref
        self.subdirectory = subdirectory
        try validate()
    }

    // Git tree paths are byte strings. Swift's default String equality also
    // matches canonically equivalent names, which can be distinct directories.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.owner == rhs.owner && lhs.repository == rhs.repository && lhs.ref == rhs.ref
            && lhs.subdirectory.utf8.elementsEqual(rhs.subdirectory.utf8)
    }

    public func validate() throws {
        let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-".utf8
        let token = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-".utf8
        let parts = ref.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...39).contains(owner.utf8.count), owner.utf8.allSatisfy(letters.contains),
              !owner.hasPrefix("-"), !owner.hasSuffix("-"),
              (1...100).contains(repository.utf8.count), repository.utf8.allSatisfy(token.contains),
              repository != ".", repository != "..",
              (1...128).contains(ref.utf8.count), (1...8).contains(parts.count), !ref.contains(".."),
              parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".") && !$0.hasSuffix(".lock")
                  && $0.utf8.allSatisfy(token.contains) }),
              subdirectory.isEmpty || SourcePath.valid(subdirectory)
        else { throw KnowledgeError.invalidSource }
    }
}

enum SourcePath {
    static let maxFile = 1_048_576
    static let maxTotal = 16 * maxFile
    static let maxDocuments = 256
    static let maxFolders = 256

    // A combining mark immediately after a dot or slash can join that ASCII
    // character into a single grapheme. Git and POSIX still see the raw bytes.
    static func components(_ path: String) -> [String] {
        path.utf8.split(separator: 0x2F, maxSplits: 16, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    static func validLabel(_ name: String) -> Bool {
        name.utf8.first != 0x2E && !name.utf8.contains(0x2F) && !name.utf8.contains(0x5C)
            && !name.unicodeScalars.contains { CharacterSet.controlCharacters.union(.newlines).contains($0)
                || $0.properties.isBidiControl }
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.utf8.count <= 255
    }

    static func valid(_ path: String) -> Bool {
        guard path.utf8.count <= 2_048 else { return false }
        let parts = components(path)
        return (1...16).contains(parts.count) && parts.allSatisfy(validLabel)
    }

    static func accepts(_ path: String) -> Bool {
        ["md", "markdown", "json"].contains((path as NSString).pathExtension.lowercased())
    }

    static func parent(_ path: String) -> String {
        components(path).dropLast().joined(separator: "/")
    }
}

struct FrozenDocument: Sendable {
    let path: String
    let bytes: Data
}

struct FrozenSource: Sendable {
    let documents: [FrozenDocument]
    let commitSHA: String?
    let skipped: Int
}

/// Resolve every component against an already open descriptor. A symlink swapped
/// into the tree during enumeration cannot redirect a subsequent read.
struct DirectorySource {
    private struct Stamp: Equatable {
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let changed: [Int64]

        init(_ value: stat) {
            device = UInt64(truncatingIfNeeded: value.st_dev)
            inode = UInt64(truncatingIfNeeded: value.st_ino)
            size = Int64(value.st_size)
            #if canImport(Darwin)
            let modified = value.st_mtimespec, status = value.st_ctimespec
            #else
            let modified = value.st_mtim, status = value.st_ctim
            #endif
            changed = [Int64(modified.tv_sec), Int64(modified.tv_nsec), Int64(status.tv_sec), Int64(status.tv_nsec)]
        }
    }

    private var result = [FrozenDocument]()
    private var paths = Set<String>()
    private var count = 0
    private var skipped = 0
    private var remaining = SourcePath.maxTotal

    mutating func snapshot(_ directory: URL) throws -> FrozenSource {
        guard directory.isFileURL, directory.user == nil, directory.password == nil,
              directory.query == nil, directory.fragment == nil,
              !directory.path.isEmpty, !directory.path.contains("\0") else { throw KnowledgeError.invalidSource }
        #if os(macOS)
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        #endif
        try visit(parent: AT_FDCWD, name: directory.path, path: "", url: directory)
        return FrozenSource(documents: result, commitSHA: nil, skipped: skipped)
    }

    private mutating func visit(parent: Int32, name: String, path: String, url: URL) throws {
        try Task.checkCancellation()
        guard path.isEmpty || SourcePath.valid(path) else { throw KnowledgeError.invalidSource }
        var raw = stat()
        guard fstatat(parent, name, &raw, AT_SYMLINK_NOFOLLOW) == 0 else { throw KnowledgeError.unreadable }
        let folder = (raw.st_mode & S_IFMT) == S_IFDIR
        guard folder || (!path.isEmpty && (raw.st_mode & S_IFMT) == S_IFREG && raw.st_nlink == 1)
        else { throw KnowledgeError.invalidSource }
        #if os(macOS)
        let info = try url.resourceValues(forKeys: [.isAliasFileKey, .isHiddenKey, .isPackageKey])
        if !path.isEmpty && info.isHidden == true { skipped += 1; return }
        guard info.isAliasFile != true, !folder || info.isPackage != true else { throw KnowledgeError.invalidSource }
        #endif
        if !folder && !SourcePath.accepts(path) { skipped += 1; return }
        guard paths.insert(path).inserted else { throw KnowledgeError.conflict }
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (folder ? O_DIRECTORY : 0)
        let fd = openat(parent, name, flags)
        guard fd >= 0 else { throw KnowledgeError.unreadable }
        defer { close(fd) }
        var actual = stat()
        guard fstat(fd, &actual) == 0, Stamp(raw) == Stamp(actual) else { throw KnowledgeError.stalePreview }
        if folder {
            for child in try names(fd) {
                let childPath = path.isEmpty ? child : path + "/" + child
                try visit(parent: fd, name: child, path: childPath, url: url.appendingPathComponent(child))
            }
        } else {
            let cap = min(SourcePath.maxFile, remaining)
            guard result.count < SourcePath.maxDocuments, (0...cap).contains(Int(actual.st_size)) else {
                throw KnowledgeError.limit
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            var data = Data()
            while let next = try handle.read(upToCount: cap - data.count + 1), !next.isEmpty {
                try Task.checkCancellation()
                data.append(next)
                guard data.count <= cap else { throw KnowledgeError.limit }
            }
            guard data.count == actual.st_size else { throw KnowledgeError.stalePreview }
            result.append(FrozenDocument(path: path, bytes: data))
            remaining -= data.count
        }
        var after = stat()
        guard fstatat(parent, name, &after, AT_SYMLINK_NOFOLLOW) == 0, Stamp(after) == Stamp(actual)
        else { throw KnowledgeError.stalePreview }
    }

    private mutating func names(_ fd: Int32) throws -> [String] {
        let copy = dup(fd)
        guard copy >= 0 else { throw KnowledgeError.unreadable }
        guard let stream = fdopendir(copy) else { close(copy); throw KnowledgeError.unreadable }
        defer { closedir(stream) }
        var names = [String]()
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw KnowledgeError.unreadable }
                break
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { raw in
                String(validating: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard let name, !name.isEmpty, !name.utf8.contains(0x2F) else { throw KnowledgeError.invalidSource }
            if name == "." || name == ".." { continue }
            count += 1
            guard count <= 16_384 else { throw KnowledgeError.limit }
            if name.utf8.first == 0x2E { skipped += 1; continue }
            names.append(name)
        }
        return names.sorted()
    }
}

typealias RepositoryFetch = @Sendable (URL, Int, @escaping ModelAuthorization) async throws -> Data

extension GitHubSource {
    private struct Commit: Decodable {
        let sha: String
        let commit: Body
        struct Body: Decodable {
            let tree: Hash
            struct Hash: Decodable { let sha: String }
        }
    }

    private struct Tree: Decodable {
        let sha: String
        let truncated: Bool
        let tree: [Entry]
        struct Entry: Decodable {
            let path: String
            let type: String
            let mode: String
            let size: Int?
            let sha: String
        }
    }

    private struct Blob: Decodable {
        let sha: String
        let encoding: String
        let content: String
        let size: Int
    }

    private static func validSHA(_ id: String) -> Bool {
        id.utf8.count == 40 && id.utf8.allSatisfy("0123456789abcdef".utf8.contains)
    }

    private func get<Value: Decodable>(_ suffix: String, limit: Int, maxKeys: Int = 2_048,
                                        fetch: RepositoryFetch, authorize: @escaping ModelAuthorization) async throws -> Value {
        try Task.checkCancellation()
        guard let url = URL(string: "https://api.github.com/repos/\(owner)/\(repository)/" + suffix)
        else { throw KnowledgeError.invalidSource }
        try RepositoryURL.validate(url)
        let data = try await fetch(url, limit, authorize)
        try Task.checkCancellation()
        guard (try? MCPFrame.decode(data, maxBytes: limit, maxKeys: maxKeys)) != nil,
              let value = try? JSONDecoder().decode(Value.self, from: data)
        else { throw KnowledgeError.invalidRepositoryResponse }
        return value
    }

    func snapshot(fetch: RepositoryFetch, authorize: @escaping ModelAuthorization) async throws -> FrozenSource {
        try validate()
        let encoded = ref.split(separator: "/").joined(separator: "%2F")
        let pin: Commit = try await get("commits/" + encoded, limit: 2_097_152, maxKeys: 32_768,
                                        fetch: fetch, authorize: authorize)
        let sha = pin.commit.tree.sha
        guard Self.validSHA(pin.sha), Self.validSHA(sha), !Self.validSHA(ref.lowercased()) || ref.lowercased() == pin.sha
        else { throw KnowledgeError.invalidRepositoryResponse }
        let source: Tree = try await get("git/trees/" + sha + "?recursive=1", limit: 8_388_608, maxKeys: 150_000,
                                        fetch: fetch, authorize: authorize)
        guard source.sha == sha, source.tree.count <= 16_384 else { throw KnowledgeError.invalidRepositoryResponse }
        guard !source.truncated else { throw KnowledgeError.incompleteTree }
        let prefix = subdirectory.isEmpty ? "" : subdirectory + "/"
        var paths = Set<String>()
        var candidates = [(String, String, Int)]()
        var skipped = 0, remaining = SourcePath.maxTotal
        for entry in source.tree {
            try Task.checkCancellation()
            guard entry.path.utf8.starts(with: prefix.utf8), entry.type == "blob", SourcePath.accepts(entry.path)
            else { skipped += 1; continue }
            let path = String(decoding: entry.path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
            guard path.utf8.count <= 2_048 else { throw KnowledgeError.limit }
            if SourcePath.components(path).contains(where: { $0.utf8.first == 0x2E && $0 != ".." && $0 != "." }) {
                skipped += 1
                continue
            }
            guard SourcePath.valid(path), ["100644", "100755"].contains(entry.mode),
                  paths.insert(path).inserted, Self.validSHA(entry.sha), let size = entry.size
            else { throw KnowledgeError.invalidRepositoryResponse }
            guard candidates.count < SourcePath.maxDocuments, (0...min(remaining, SourcePath.maxFile)).contains(size)
            else { throw KnowledgeError.limit }
            candidates.append((path, entry.sha, size))
            remaining -= size
        }
        var documents = [FrozenDocument]()
        for (path, hash, size) in candidates.sorted(by: { $0.0 < $1.0 }) {
            let blob: Blob = try await get("git/blobs/" + hash, limit: 2_097_152, fetch: fetch, authorize: authorize)
            let clean = blob.content.filter { $0 != "\n" && $0 != "\r" && $0 != "\r\n" }
            guard blob.sha == hash, blob.encoding == "base64", blob.size == size,
                  let bytes = Data(base64Encoded: clean), bytes.count == size
            else { throw KnowledgeError.invalidRepositoryResponse }
            documents.append(FrozenDocument(path: path, bytes: bytes))
        }
        try await authorize()
        return FrozenSource(documents: documents, commitSHA: pin.sha, skipped: skipped)
    }
}
