import LifeAgent
import LifeCore
import SwiftUI

struct ControlKnowledge: View {
    let resources: ControlResources
    let onChange: @MainActor () -> Void
    let onOpen: (@MainActor (Reference) -> Void)?

    init(resources: ControlResources, onChange: @escaping @MainActor () -> Void,
         onOpen: (@MainActor (Reference) -> Void)? = nil) {
        self.resources = resources
        self.onChange = onChange
        self.onOpen = onOpen
    }

    var body: some View {
        KnowledgePane(resources: resources, onChange: onChange, onOpen: onOpen)
            .id(resources.knowledgeEpoch)
    }
}

private enum KnowledgePhase {
    case sources, editor(remote: Bool), approval(ControlRepositoryReview)
    case preview(KnowledgePreview), receipt(KnowledgeSync), removal(KnowledgeBinding)
}

private struct KnowledgeDraft {
    var name = ""
    var space = Space.study
    var owner = ""
    var repository = ""
    var ref = ""
    var subdirectory = ""

    var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    func source() throws -> GitHubSource {
        try GitHubSource(owner: owner, repository: repository, ref: ref, subdirectory: subdirectory)
    }
}

private struct KnowledgePane: View {
    let resources: ControlResources
    let onChange: @MainActor () -> Void
    let onOpen: (@MainActor (Reference) -> Void)?
    @State private var phase = KnowledgePhase.sources
    @State private var draft = KnowledgeDraft()
    @State private var work: Task<Void, Never>?
    @State private var reading = false
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                switch phase {
                case .sources: sources
                case .editor(let remote): editor(remote: remote)
                case .approval(let request): approval(request)
                case .preview(let value):
                    ControlKnowledgePreview(resources: resources, preview: value, cancel: reset) { ids in
                        save(value, selected: ids)
                    }
                    .id(value.id)
                case .receipt(let result): receipt(result)
                case .removal(let binding): removal(binding)
                }
            }
            .disabled(work != nil)
            if let issue { InlineIssue(text: issue) }
            if work != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    if reading {
                        Text(tr("Reading source…")).foregroundStyle(.secondary)
                        Spacer()
                        Button(tr("Cancel")) { stop() }.keyboardShortcut(.cancelAction)
                    }
                }
            }
        }
        .padding()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("control.knowledge")
        .task {
            do { try await resources.refreshBindings() }
            catch is CancellationError { return }
            catch { issue = controlKnowledgeMessage(error) }
        }
        .onDisappear { stop() }
    }

    private var sources: some View {
        Group {
            HStack {
                Text(tr("Knowledge Sources")).font(.title2.bold())
                Spacer()
                Button(tr("Refresh"), systemImage: "arrow.clockwise") {
                    perform { try await resources.refreshBindings() }
                }
                .labelStyle(.iconOnly)
                .help(tr("Refresh"))
            }
            Text(tr("Preview Markdown and JSON before saving a local copy. Agents need separate approval to read it."))
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button(tr("Local Folder…"), systemImage: "folder.badge.plus") { edit(remote: false) }
                    .keyboardShortcut("k", modifiers: [.command, .option])
                    .accessibilityIdentifier("control.knowledge.local")
                Button(tr("Public GitHub Repository…"), systemImage: "network") { edit(remote: true) }
                    .accessibilityIdentifier("control.knowledge.github")
            }
            List(resources.bindings) { source in
                VStack(alignment: .leading, spacing: 8) {
                    bindingInfo(source)
                    HStack {
                        if let onOpen {
                            Button(tr("Open Folder")) { onOpen(source.folder) }
                                .accessibilityIdentifier("control.knowledge.folder")
                        }
                        Button(tr("Check for Changes…")) { update(source) }
                            .accessibilityIdentifier("control.knowledge.sync")
                        Spacer()
                        Button(tr("Detach…")) { issue = nil; phase = .removal(source) }
                            .accessibilityIdentifier("control.knowledge.detach")
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                }
                .padding(.vertical, 6)
            }
            .listStyle(.inset)
            .overlay {
                if resources.bindings.isEmpty {
                    ContentUnavailableView(tr("No sources connected"), systemImage: "books.vertical")
                }
            }
        }
    }

    @ViewBuilder
    private func bindingInfo(_ binding: KnowledgeBinding) -> some View {
        Label {
            Text(verbatim: binding.name).font(.headline)
        } icon: {
            Image(systemName: binding.github == nil ? "folder" : "network")
        }
        Text(fmt("%lld files · %@", binding.count, binding.space.title)).foregroundStyle(.secondary)
        if let github = binding.github {
            Text(verbatim: github.controlLocation).textSelection(.enabled).font(.callout)
            if let hash = binding.commitSHA {
                Text(verbatim: hash).font(.caption.monospaced()).textSelection(.enabled)
            }
        } else {
            Text(tr("Choose the local folder again for each sync.")).font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func editor(remote: Bool) -> some View {
        Text(remote ? tr("Connect a Public Repository") : tr("Connect a Local Folder")).font(.title2.bold())
        Form {
            Section {
                TextField(tr("Source name"), text: $draft.name)
                    .accessibilityIdentifier("control.knowledge.name")
                SpacePicker(space: $draft.space)
                if draft.space == .restricted {
                    Text(tr("Private sources stay unavailable to Agents.")).font(.callout)
                }
            }
            if remote {
                Section(tr("Public GitHub repository")) {
                    TextField(tr("Owner"), text: $draft.owner)
                        .accessibilityIdentifier("control.knowledge.owner")
                    TextField(tr("Repository"), text: $draft.repository)
                        .accessibilityIdentifier("control.knowledge.repository")
                    TextField(tr("Branch, tag or commit"), text: $draft.ref)
                        .accessibilityIdentifier("control.knowledge.ref")
                    TextField(tr("Subfolder (optional)"), text: $draft.subdirectory)
                        .accessibilityIdentifier("control.knowledge.subdirectory")
                    Text(tr("The next step shows what GitHub will receive. No request has been sent."))
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Section {
                    Text(tr("Choose a folder you want LifeOS to read, including its subfolders. You can select a local Git checkout."))
                    Text(tr("Hidden entries are skipped. Links, aliases and packages can prevent import."))
                }
            }
            Section {
                Text(tr("Up to 256 documents, 1 MiB per file and 16 MiB per preview."))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        HStack {
            Spacer()
            Button(tr("Cancel")) { reset() }.keyboardShortcut(.cancelAction)
            Button(remote ? tr("Review Request…") : tr("Choose Folder…")) {
                if remote {
                    do { try request(draft.source(), name: draft.title, space: draft.space) }
                    catch { issue = controlKnowledgeMessage(error) }
                } else { chooseFolder(name: draft.title, space: draft.space) }
            }
            .disabled(draft.title.isEmpty || remote && (draft.owner.isEmpty || draft.repository.isEmpty || draft.ref.isEmpty))
            .accessibilityIdentifier("control.knowledge.review")
        }
    }

    @ViewBuilder
    private func approval(_ review: ControlRepositoryReview) -> some View {
        Label(tr("Allow a Read from GitHub?"), systemImage: "hand.raised").font(.title2.bold())
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: "GET · https://api.github.com").font(.headline.monospaced())
                Text(verbatim: review.source.controlLocation).font(.body.monospaced()).textSelection(.enabled)
                    .accessibilityIdentifier("control.knowledge.endpoint")
                Text(fmt("Save to %@ · %@", review.name, review.space.title))
                Divider()
                Text(tr("LifeOS sends the owner, repository, revision and Git object IDs to api.github.com. It requests the commit, file tree and matching Markdown and JSON files."))
                Text(tr("The subfolder filter runs locally. No local text, file path or login credential is sent."))
                Text(tr("Approval applies to one preview. Review the downloaded files before importing."))
                Text(fmt("Expires %@", review.expires.formatted(date: .omitted, time: .standard)))
                    .font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        Divider()
        HStack {
            Spacer()
            Button(tr("Cancel")) { reset() }.keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("control.knowledge.decline")
            Button(tr("Approve This Read")) {
                perform(reading: true) {
                    let value = try await resources.approveOnce(review)
                    try show(value)
                }
            }
            .accessibilityIdentifier("control.knowledge.approve")
        }
    }

    @ViewBuilder
    private func removal(_ source: KnowledgeBinding) -> some View {
        Text(tr("Detach Source?")).font(.title2.bold())
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                bindingInfo(source)
                Text(tr("Future syncs will stop. This keeps imported files, prior versions, citations and the original repository. Detaching does not revoke existing access to imported material."))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        HStack {
            Spacer()
            Button(tr("Cancel")) { reset() }.keyboardShortcut(.cancelAction)
            Button(tr("Detach"), role: .destructive) {
                perform {
                    try await resources.detach(source)
                    reset()
                    onChange()
                    try await resources.refreshBindings()
                }
            }
            .accessibilityIdentifier("control.knowledge.confirmDetach")
        }
    }

    @ViewBuilder
    private func receipt(_ result: KnowledgeSync) -> some View {
        Label(fmt("Saved %lld documents", result.records.count), systemImage: "checkmark.circle")
            .font(.title2.bold())
        Text(tr("Open a saved version to select excerpts. Compare related items in World Tree or Super Timeline."))
            .font(.callout).foregroundStyle(.secondary)
        List(result.records) { record in
            HStack {
                Text(verbatim: record.content.fields["knowledge.path"] ?? record.content.title)
                Spacer()
                if let onOpen {
                    Button(tr("Open")) { onOpen(record.ref) }.buttonStyle(.bordered)
                        .accessibilityIdentifier("control.knowledge.open")
                }
            }
        }
        .listStyle(.inset)
        HStack {
            if let onOpen { Button(tr("Open Folder")) { onOpen(result.binding.folder) } }
            Spacer()
            Button(tr("Done")) { reset() }.keyboardShortcut(.defaultAction)
        }
    }

    private func edit(remote: Bool) {
        issue = nil
        draft = KnowledgeDraft()
        phase = .editor(remote: remote)
    }

    private func update(_ binding: KnowledgeBinding) {
        if let github = binding.github {
            do { try request(github, name: binding.name, space: binding.space, updating: binding) }
            catch { issue = controlKnowledgeMessage(error) }
        } else {
            chooseFolder(name: binding.name, space: binding.space, updating: binding)
        }
    }

    private func request(_ source: GitHubSource, name: String, space: Space,
                         updating: KnowledgeBinding? = nil) throws {
        issue = nil
        let review = try resources.review(github: source, name: name, space: space, updating: updating)
        phase = .approval(review)
    }

    private func chooseFolder(name: String, space: Space, updating: KnowledgeBinding? = nil) {
        let epoch = resources.knowledgeEpoch
        perform(reading: true) {
            guard let directory = await FilePanels.folder(tr("Choose the Markdown or JSON folder to preview."))
            else { return }
            try Task.checkCancellation()
            guard resources.knowledgeEpoch == epoch else { throw KnowledgeError.stalePreview }
            let value = try await resources.stage(directory: directory, name: name, space: space, updating: updating)
            try show(value)
        }
    }

    private func show(_ preview: KnowledgePreview) throws {
        guard !Task.isCancelled else { preview.revoke(); throw CancellationError() }
        phase = .preview(preview)
    }

    private func save(_ preview: KnowledgePreview, selected: Set<UUID>) {
        perform {
            let result = try await resources.importSelected(selected, from: preview)
            preview.revoke()
            phase = .receipt(result)
            onChange()
            try await resources.refreshBindings()
        }
    }

    private func reset() {
        if case .approval(let pending) = phase { pending.revoke() }
        if case .preview(let pending) = phase { pending.revoke() }
        phase = .sources
        draft = KnowledgeDraft()
        issue = nil
    }

    private func stop() {
        work?.cancel()
        reset()
    }

    private func perform(reading: Bool = false, _ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        self.reading = reading
        issue = nil
        work = Task {
            defer { self.reading = false; work = nil }
            do { try await action() }
            catch is CancellationError { return }
            catch {
                guard !Task.isCancelled else { return }
                if case .approval(let request) = phase {
                    request.revoke()
                    phase = request.updating == nil ? .editor(remote: true) : .sources
                }
                issue = controlKnowledgeMessage(error)
            }
        }
    }
}
