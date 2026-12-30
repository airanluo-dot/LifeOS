import Foundation
import LifeAgent
import LifeCore

private struct BindingRow: Encodable {
    let ref: String
    let folder: String
    let name: String
    let space: Space
    let count: Int
    let github: GitHubSource?
    let commitSHA: String?

    init(_ binding: KnowledgeBinding) {
        ref = binding.ref.url.absoluteString
        folder = binding.folder.url.absoluteString
        name = binding.name
        space = binding.space
        count = binding.count
        github = binding.github
        commitSHA = binding.commitSHA
    }
}

private struct SourceChoice {
    let directory: URL?
    let github: GitHubSource?
    let name: String
    let space: Space
    let updating: Reference?

    var binding: String? { updating?.url.absoluteString }
}

private struct RepositoryRead: Encodable {
    let method = "GET"
    let host = "api.github.com"
    let resources = ["commit", "tree", "Markdown/JSON blobs"]
    let sendsCredentials = false
    let sendsLocalContent = false
    let source: GitHubSource
    let name: String
    let space: Space
    let updating: String?
}

private struct FileReview: Encodable {
    let index: Int
    let path: String
    let bytes: Int
    let sha256: String?
    let state: String
    let match: String
    let selectable: Bool
    let previous: String?
    let issue: String?

    init(_ index: Int, _ file: KnowledgeItem) {
        self.index = index
        path = file.path
        bytes = file.bytes
        sha256 = file.sourceDigest
        state = file.state.rawValue
        match = file.match.rawValue
        selectable = file.selectable
        previous = file.previous?.url.absoluteString
        issue = file.issue?.rawValue
    }
}

private struct SourceReview: Encodable {
    let name: String
    let space: Space
    let updating: String?
    let github: GitHubSource?
    let commitSHA: String?
    let skipped: Int
    let files: [FileReview]
    let suggested: [Int]
}

extension ResourceCommand {
    func knowledge() async throws {
        let db = try library(write: commit)
        let store = KnowledgeBase(library: db)
        if action == "list" {
            try require(0)
            try json(try await store.bindings().map(BindingRow.init))
            return
        }
        if action == "detach" {
            try require(1, allowing: ["--confirm"])
            let binding = try await enrolled(in: store)
            let request = try review("knowledge.detach", BindingRow(binding), library: db)
            guard try confirmed(request) else { return }
            try await store.detach(binding.ref)
            try json(["detached": binding.ref.url.absoluteString, "confirmation": request.sha256])
            return
        }
        let source = try await choice(in: store)
        let selected = try selection()
        // A fresh attachment after detach is a new operation, even when
        // every source byte is already present. Keep concurrent confirmations
        // for the same enrollment generation on one receipt key.
        let enrollment = source.updating == nil
            ? try await store.latestEnrollment(named: source.name)?.url.absoluteString ?? "" : ""
        let preview: KnowledgePreview
        let location: String
        if let directory = source.directory {
            location = try Self.fileIdentity(directory, folder: true)
            preview = try await store.preview(directory: directory, name: source.name,
                                              space: source.space, updating: source.updating)
            guard try Self.fileIdentity(directory, folder: true) == location else {
                preview.revoke()
                throw KnowledgeError.stalePreview
            }
        } else if let github = source.github {
            location = ""
            let permission = RepositoryRead(source: github, name: source.name, space: source.space,
                                             updating: source.binding)
            let request = try review("knowledge.github.read", permission, library: db, source: enrollment)
            guard let approved = value("--github") else {
                guard !commit else { throw ControlFailure.approvalRequired }
                try json(request)
                return
            }
            guard approved == request.sha256 else { throw ControlFailure.stalePreview }
            let deadline = ContinuousClock.now.advanced(by: .seconds(600))
            preview = try await store.preview(github: github, name: source.name, space: source.space,
                                              updating: source.updating) {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw ControlFailure.expired }
            }
        } else { throw KnowledgeError.invalidSource }
        defer { preview.revoke() }
        let rows = preview.items.enumerated().map { FileReview($0.offset + 1, $0.element) }
        let plan = SourceReview(name: source.name, space: source.space, updating: source.binding, github: source.github,
                                commitSHA: preview.commitSHA, skipped: preview.skipped, files: rows,
                                suggested: rows.filter { $0.state == KnowledgeState.new.rawValue }.map(\.index))
        let baseline = enrollment.isEmpty ? location : location + "\u{0}" + enrollment
        let request = try review("knowledge." + action, plan, library: db, source: baseline)
        if !commit, value("--text") != nil {
            try await displayText(preview, review: request, library: db)
            return
        }
        guard try confirmed(request) else { return }
        let ids = try selected.map { index -> UUID in
            guard preview.items.indices.contains(index - 1), preview.items[index - 1].selectable
            else { throw KnowledgeError.noSelection }
            return preview.items[index - 1].id
        }
        let command = try Self.commandID(request.sha256, selected: selected)
        let result = try await store.commit(preview, selected: Set(ids), request: command)
        struct Receipt: Encodable {
            let confirmation: String
            let request: UUID
            let binding: BindingRow
            let records: [String]
        }
        try json(Receipt(confirmation: request.sha256, request: command, binding: BindingRow(result.binding),
                         records: result.records.map { $0.ref.url.absoluteString }))
    }

    private func enrolled(in store: KnowledgeBase) async throws -> KnowledgeBinding {
        let pin = try ControlCommand.pin(fields[0])
        guard let binding = try await store.bindings().first(where: { $0.ref == pin })
        else { throw KnowledgeError.stalePreview }
        return binding
    }

    private func choice(in store: KnowledgeBase) async throws -> SourceChoice {
        let options: Set<String> = commit ? ["--select", "--confirm"] : ["--text"]
        switch action {
        case "local":
            try require(3, allowing: options)
            guard let space = Space(rawValue: fields[2]) else { throw ToolFailure.usage }
            return SourceChoice(directory: ControlCommand.url(fields[0]), github: nil,
                                name: fields[1], space: space, updating: nil)
        case "github":
            try require(5, allowing: options.union(["--github", "--subdirectory"]))
            guard let space = Space(rawValue: fields[4]) else { throw ToolFailure.usage }
            let source = try GitHubSource(owner: fields[0], repository: fields[1], ref: fields[2],
                                          subdirectory: value("--subdirectory") ?? "")
            return SourceChoice(directory: nil, github: source, name: fields[3], space: space, updating: nil)
        case "sync":
            try require(1, allowing: options.union(["--folder", "--github"]))
            let binding = try await enrolled(in: store)
            let directory = value("--folder").map(ControlCommand.url)
            guard binding.github != nil ? directory == nil : (directory != nil && value("--github") == nil)
            else { throw ToolFailure.usage }
            return SourceChoice(directory: directory, github: binding.github,
                                name: binding.name, space: binding.space, updating: binding.ref)
        default: throw ToolFailure.usage
        }
    }

    private func selection() throws -> [Int] {
        guard commit else { return [] }
        guard let list = value("--select"), list.utf8.count <= 2_048 else { throw KnowledgeError.noSelection }
        let indices = try list.split(separator: ",", omittingEmptySubsequences: false).map { text in
            guard let index = Int(text), (1...512).contains(index), String(index) == text
            else { throw KnowledgeError.noSelection }
            return index
        }
        guard (1...256).contains(indices.count), Set(indices).count == indices.count else {
            throw KnowledgeError.noSelection
        }
        return indices.sorted()
    }

    /// Two simultaneous invocations must not create two independent bindings.
    /// Both reach the same LifeCore receipt key even when their staging IDs differ.
    private static func commandID(_ hash: String, selected: [Int]) throws -> UUID {
        let payload = hash + "/" + selected.map(String.init).joined(separator: ",")
        let raw = Array(digest(Data(payload.utf8)))
        let code = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(raw[$0]) }.joined(separator: "-")
        guard let id = UUID(uuidString: code) else { throw LibraryError.invalidCommand }
        return id
    }

    private func displayText(_ preview: KnowledgePreview, review: ResourceReview<SourceReview>,
                             library: Library) async throws {
        struct TextReview: Encodable {
            let index: Int
            let incoming: String
            let previous: String?
        }
        struct Disclosure: Encodable {
            let sha256: String
            let library: UUID
            let recovered: Bool
            let action: String
            let preview: SourceReview
            let texts: [TextReview]
        }
        var texts = [TextReview]()
        for (offset, item) in preview.items.enumerated() {
            var previous: String?
            if item.state == .changed, let prior = item.previous {
                previous = try await library.read(prior).content.text
            }
            texts.append(TextReview(index: offset + 1, incoming: item.text, previous: previous))
        }
        try json(Disclosure(sha256: review.sha256, library: review.library, recovered: review.recovered,
                            action: review.action, preview: review.preview, texts: texts))
    }
}
