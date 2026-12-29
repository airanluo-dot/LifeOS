import LifeAgent
import LifeCore
import LifeExtensions
import SwiftUI

struct ReaderView: View {
    @Bindable var workspace: Workspace
    let session: OpenLibrary
    let reference: Reference
    let record: Record
    let latest: Record?
    @State private var position = ScrollPosition(edge: .top)
    @State private var didRestorePosition = false

    private var focusedFinding: Bool {
        record.kind == "artifact" && reference.fragment != nil &&
            (try? FindingIndex.sources(for: reference, in: record)) != nil
    }
    private var historical: Bool { latest.map { $0.revision != record.revision } ?? false }
    private var editable: Bool {
        !historical && record.content.fields["locked"] != "true" && record.content.fields["module.id"] == nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                if historical, let latest {
                    HistoryBanner(workspace: workspace, record: record, latest: latest)
                }
                if let anchor = record.fragment(reference) {
                    SelectedExcerpt(workspace: workspace, record: record, fragment: anchor)
                }
                if focusedFinding {
                    FindingPanel(workspace: workspace, session: session, finding: reference)
                } else {
                    mainContent
                }
                if !focusedFinding && !record.content.fragments.isEmpty && record.content.fields["module.id"] == nil {
                    FragmentList(workspace: workspace, record: record, reference: reference)
                }
                if !focusedFinding && record.kind != "folder" && !record.content.links.isEmpty {
                    ActionsAndSources(workspace: workspace, record: record)
                }
                if let edge = record.content.edge {
                    EdgeView(workspace: workspace, edge: edge)
                }
                if ["claim", "plan", "decision", "project"].contains(record.kind) {
                    RelatedItems(workspace: workspace, session: session, reference: reference)
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 22)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollPosition($position)
        .onAppear {
            if let scroll = workspace.context.navigation.current?.scroll, scroll > 0 {
                position.scrollTo(y: scroll)
            }
            didRestorePosition = true
        }
        .onScrollGeometryChange(for: Int.self) { geometry in
            Int((geometry.contentOffset.y + geometry.contentInsets.top).rounded())
        } action: { _, y in
            guard didRestorePosition, workspace.focus == reference else { return }
            workspace.context.rememberPosition(scroll: Double(y))
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(Kind.name(record.kind), systemImage: Kind.symbol(record.kind))
                if record.space == .restricted {
                    Label(tr("Private"), systemImage: "lock.fill")
                }
                Spacer()
                Menu {
                    if editable && (Kind.writable.contains(record.kind) || record.kind == "text") {
                        Button(tr("Edit…")) { workspace.prompt = Prompt(.edit(record, record.kind)) }
                    }
                    if editable && ["audio", "video"].contains(record.kind) {
                        Button(tr("Edit Transcript…")) { workspace.prompt = Prompt(.transcript(record)) }
                    }
                    if record.content.original != nil {
                        Button(tr("Export Original…")) { workspace.exportOriginal(record) }
                        if ViewerFile.supportsPreview(record) {
                            Button(tr("Quick Look")) { workspace.previewRequest = UUID() }
                        }
                    }
                    if !record.content.text.isEmpty {
                        Button(tr("Export Text Only…")) { workspace.exportText(record) }
                    }
                    Divider()
                    ReferenceActions(workspace: workspace, ref: reference)
                } label: {
                    Label(tr("Item Actions"), systemImage: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton).labelStyle(.iconOnly).fixedSize()
                .help(tr("Item Actions"))
            }
            .font(.callout).foregroundStyle(.secondary)
            Text(verbatim: record.content.title)
                .accessibilityIdentifier("reader.title.\(record.kind)")
                .font(.title.bold()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline) {
                Text(record.recordedMS.instant.formatted(date: .long, time: .shortened))
                if let scope = record.content.fields["scope"], record.kind == "claim" {
                    Text(verbatim: "· \(scope)")
                }
            }
            .font(.callout).foregroundStyle(.secondary)
            if editable && Kind.writable.contains(record.kind) {
                HStack {
                    Button(tr("Edit…")) { workspace.prompt = Prompt(.edit(record, record.kind)) }
                    Button(tr("Add Relation…")) { workspace.prompt = Prompt(.relate(reference, nil)) }
                }.controlSize(.small)
            }
        }
    }

    @ViewBuilder private var mainContent: some View {
        if let unresolved = record.content.fields["unresolvedAnchors"] {
            Label(fmt("%@ excerpts remain on an older version.", unresolved), systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
        }
        if record.content.fields["control"] == "1" {
            if [ControlKind.agent, ControlKind.workflow, ControlKind.schedule, ControlKind.imported, ControlKind.run]
                .contains(record.kind), !historical {
                Button(tr("Open in Agent Control Center"), systemImage: Destination.control.symbol) {
                    workspace.openControl(.record(record.ref))
                }.accessibilityIdentifier("control.openRecord")
            }
            if record.kind == ControlKind.result || record.kind == "selection" {
                if let name = record.content.fields["outputFormat"], let format = AgentOutputFormat(rawValue: name) {
                    Label(format.controlTitle + " · " + tr("Unverified"), systemImage: "doc.text")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let run = record.content.fields["runID"].flatMap(UUID.init(uuidString:)) {
                    Button(tr("View Generating Run")) { workspace.openControl(.origin(run, output: record.ref)) }
                        .accessibilityIdentifier("control.origin")
                }
            }
        }
        if record.kind == "folder" {
            FolderContents(workspace: workspace, session: session, record: record, historical: historical)
        } else if record.kind == "bookmark", record.content.fields["savedSearch"] == "1" {
            SavedSearchView(workspace: workspace, session: session, record: record)
        } else if record.content.fields["module.id"] != nil {
            ExtensionCard(workspace: workspace, record: record, reference: reference)
        } else if ["audio", "video"].contains(record.kind) {
            MediaReader(workspace: workspace, session: session, record: record,
                        reference: reference, editable: editable)
        } else if record.kind == "pdf" {
            PDFReader(workspace: workspace, session: session, record: record,
                      reference: reference, editable: editable)
        } else if record.kind == "image" {
            ImageReader(session: session, record: record)
        } else if record.kind == "canvas" {
            BoardView(workspace: workspace, record: record, editable: editable)
        } else if record.kind == "taskDefinition", record.content.fields["task"] == "lifeos.review-trigger.v1" {
            ReminderDetail(workspace: workspace, session: session, record: record)
        } else if record.kind == "task", record.content.fields["task"] == "lifeos.review-batch.v1" {
            BatchDetail(workspace: workspace, session: session, record: record)
        } else if record.kind == "run" {
            RunSummary(workspace: workspace, session: session, record: record)
        } else if ["review", "artifact"].contains(record.kind) {
            CitationText(workspace: workspace, record: record)
        } else if !record.content.text.isEmpty {
            TextReader(workspace: workspace, record: record, reference: reference)
        } else if record.content.original != nil {
            Label(tr("Original preserved. No text was extracted."), systemImage: "doc")
                .foregroundStyle(.secondary)
            Button(tr("Export Original…")) { workspace.exportOriginal(record) }
        }
        if record.kind == "claim" {
            Label(tr("A citation records a source. It does not establish that the claim is true."),
                  systemImage: "info.circle")
                .font(.callout).foregroundStyle(.secondary)
        }
        if record.kind == "project", editable {
            Button(tr("Add Selection to Project")) {
                workspace.run(tr("Updating project…")) { model in
                    var body = record.content
                    for ref in model.selection where !body.links.contains(ref) && ref.object != record.id {
                        body.links.append(ref)
                    }
                    guard body.links != record.content.links else { throw WorkspaceError.empty }
                    try await model.write(.revise(base: record.ref, content: body), reason: tr("Add Selection to Project"))
                }
            }.disabled(workspace.selection.isEmpty)
        }
    }
}

private struct HistoryBanner: View {
    let workspace: Workspace
    let record: Record
    let latest: Record

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(tr("Viewing a saved version"), systemImage: "clock.arrow.circlepath")
                .font(.headline)
            HStack {
                Button(tr("Compare Changes")) { workspace.prompt = Prompt(.compare(record, latest)) }
                Button(tr("Open Latest Item")) { workspace.open(latest.ref, reason: tr("Latest version")) }
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct SelectedExcerpt: View {
    let workspace: Workspace
    let record: Record
    let fragment: Fragment

    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 2).fill(.tint).frame(width: 3)
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(fragment.location).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityIdentifier("reader.location")
                    Spacer()
                    Button(tr("Open Whole Item")) { workspace.open(record.ref, reason: tr("Whole item")) }
                        .controlSize(.small)
                }
                Text(verbatim: fragment.quote).font(.title3).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct FragmentList: View {
    let workspace: Workspace
    let record: Record
    let reference: Reference

    private var sectionTitle: String {
        if record.kind == "artifact" { return tr("Open an individual finding") }
        return ["audio", "video"].contains(record.kind) ? tr("Transcript") : tr("Excerpts")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(sectionTitle).font(.headline)
            LazyVStack(alignment: .leading, spacing: 3) {
                ForEach(record.content.fragments) { fragment in
                    let ref = record.ref(fragment.id)
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Button {
                            if case .media = fragment.anchor, workspace.focus != ref { workspace.playOnOpen = ref }
                            workspace.open(ref, reason: fragment.location)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(fragment.location).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                                Text(verbatim: fragment.quote).multilineTextAlignment(.leading)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button { workspace.collect([ref]) } label: {
                            Label(tr("Add to Selection"), systemImage: "plus.circle")
                        }
                        .buttonStyle(.borderless).labelStyle(.iconOnly)
                        .disabled(workspace.selection.contains(ref)).help(tr("Add to Selection"))
                    }
                    .padding(9)
                    .background {
                        if ref == reference {
                            RoundedRectangle(cornerRadius: 7).fill(Color.accentColor.opacity(0.18))
                        }
                    }
                    .contextMenu { ReferenceActions(workspace: workspace, ref: ref) }
                }
            }
        }
    }
}

private struct ActionsAndSources: View {
    @Bindable var workspace: Workspace
    let record: Record

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text(title).font(.headline)
            if record.kind == "selection" {
                HStack {
                    Button(tr("Restore Selection")) {
                        do { workspace.context.basket = try CollectionState(restoring: record.content) }
                        catch { workspace.notice = Notice(error) }
                    }
                    Menu(tr("Combine")) {
                        Button(tr("Union")) { workspace.context.basket.combine(record.content.links, using: .union) }
                        Button(tr("Intersection")) { workspace.context.basket.combine(record.content.links, using: .intersection) }
                        Button(tr("Difference")) { workspace.context.basket.combine(record.content.links, using: .difference) }
                    }.fixedSize()
                }
            }
            if record.kind == "trail" || record.kind == "bookmark" {
                Button(record.kind == "trail" ? tr("Replay Trail") : tr("Return to Bookmark")) {
                    workspace.run(tr("Restoring location…")) { try await $0.replay(record) }
                }
            }
            if ["artifact", "review", "selection"].contains(record.kind) {
                Button(tr("Review Saved Inputs…")) { workspace.requestReview(record.content.links) }
            }
            LazyVStack(alignment: .leading, spacing: 7) {
                ForEach(Array(record.content.links.enumerated()), id: \.offset) { index, link in
                    ReferenceRow(workspace: workspace, ref: link, reason: title, index: index)
                }
            }
        }
    }

    private var title: String {
        switch record.kind {
        case "project": tr("Project items")
        case "trail": tr("Steps")
        case "bookmark": tr("Saved location")
        case "run": tr("Inputs and outputs")
        case "selection": tr("Saved order")
        case "canvas": tr("Board items")
        default: tr("Sources")
        }
    }
}

private struct CitationText: View {
    let workspace: Workspace
    let record: Record

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let model = record.content.fields["model"] {
                Label(model, systemImage: "desktopcomputer").font(.callout).foregroundStyle(.secondary)
            }
            Text(ReportLinks.body(record))
                .accessibilityIdentifier("reader.report")
                .lineSpacing(4).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.openURL, OpenURLAction { url in
                    guard let ref = try? Reference(url: url), record.content.links.contains(ref) else {
                        return .discarded
                    }
                    workspace.open(ref, reason: tr("Citation"))
                    return .handled
                })
            if let id = record.content.fields["runID"].flatMap(UUID.init(uuidString:)) {
                Button(tr("View Generating Run")) {
                    if record.author == "agent.control", record.content.fields["control"] == "1" {
                        workspace.openControl(.origin(id, output: record.ref))
                    } else {
                        workspace.open(Reference(library: record.library, object: id), reason: tr("Generating run"))
                    }
                }
                .accessibilityIdentifier(record.author == "agent.control" ? "control.origin" : "reader.origin")
            }
        }
    }
}

private struct RelatedItems: View {
    let workspace: Workspace
    let session: OpenLibrary
    let reference: Reference
    @State private var edges: [Record] = []
    @State private var hasMore = false
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let issue { Text(issue).foregroundStyle(.secondary) }
            if !edges.isEmpty || hasMore {
                Divider()
                Text(tr("Related")).font(.headline)
                ForEach(edges.prefix(6)) { relation in
                    if let edge = relation.content.edge {
                        let outgoing = edge.from.object == reference.object
                        HStack(alignment: .top) {
                            Label(Kind.predicate(edge.kind), systemImage: outgoing ? "arrow.right" : "arrow.left")
                                .font(.callout).foregroundStyle(.secondary)
                            ReferenceRow(workspace: workspace, ref: outgoing ? edge.to : edge.from,
                                         reason: Kind.predicate(edge.kind))
                        }
                    }
                }
                if hasMore {
                    Button(tr("Show All Connections")) {
                        workspace.changeDestination(.connections)
                    }
                }
            }
        }
        .task(id: session.generation) {
            do {
                let page = try await session.store.relationPage(for: reference, limit: 6)
                guard !Task.isCancelled else { return }
                edges = page.items
                hasMore = page.next != nil
                issue = nil
            }
            catch { issue = userMessage(error) }
        }
    }
}

struct EdgeView: View {
    let workspace: Workspace
    let edge: LifeCore.Edge

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ReferenceRow(workspace: workspace, ref: edge.from, reason: tr("Start of relation"))
            Label(Kind.predicate(edge.kind), systemImage: "arrow.down")
                .font(.callout.weight(.medium)).foregroundStyle(.secondary)
            ReferenceRow(workspace: workspace, ref: edge.to, reason: tr("End of relation"))
            Text(edge.status == "unverified" ? tr("Unverified relation") : edge.status)
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
