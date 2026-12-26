import LifeCore
import SwiftUI

struct InspectorView: View {
    @Bindable var workspace: Workspace
    let session: OpenLibrary
    let record: Record?
    let latest: Record?
    @State private var inspection = Inspection()
    @State private var issue: String?
    @State private var loading = false
    @State private var paging = false
    @State private var pending: MemoryAction?
    @State private var confirmTrash = false
    @State private var integrity: String?

    private var request: InspectionRequest {
        InspectionRequest(ref: workspace.focus, pane: workspace.context.pane, generation: session.generation)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Picker(tr("Inspector"), selection: $workspace.context.pane) {
                    ForEach(InspectorPane.allCases) { section in
                        Text(section.title).tag(section)
                    }
                }
                .labelsHidden()
                .accessibilityLabel(tr("Inspector section"))
                Spacer()
                Button {
                    workspace.context.inspector = false
                } label: {
                    Label(tr("Hide Inspector"), systemImage: "xmark")
                }
                .buttonStyle(.borderless)
                .labelStyle(.iconOnly)
                .help(tr("Hide Inspector"))
                .accessibilityIdentifier("inspector.close")
            }
            .padding(14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    if let pinned = workspace.pinnedSource {
                        heading(tr("Starting point"))
                        ReferenceRow(workspace: workspace, ref: pinned, reason: tr("Starting point"))
                        Button(tr("Unpin Starting Point")) { workspace.pinnedSource = nil }
                        Divider()
                    }
                    if loading { ProgressView().controlSize(.small) }
                    else if let issue { InlineIssue(text: issue) }
                    else if let record, let ref = workspace.focus, record.revision == ref.revision {
                        switch workspace.context.pane {
                        case .source: source(record, ref)
                        case .incoming, .outgoing: relations(record, ref)
                        case .versions: versions(record)
                        case .verification: verification(record, ref)
                        }
                    } else {
                        Text(tr("Select an item to inspect it.")).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                .controlSize(.small)
            }
        }
        .task(id: request) { await inspect(request) }
        .confirmationDialog(tr("Move this item to Trash?"), isPresented: $confirmTrash, titleVisibility: .visible) {
            Button(tr("Move to Trash"), role: .destructive) {
                guard let record else { return }
                workspace.run(tr("Move to Trash")) { workspace in
                    try await session.store.setTrashed(record.ref, true)
                    session.changed()
                    workspace.changeDestination(.library)
                    workspace.context.navigation = NavigationTrail()
                    workspace.context.listSelection = []
                    workspace.context.inspector = false
                }
            }
            Button(tr("Cancel"), role: .cancel) {}
        } message: {
            Text(tr("Hidden from search and future reviews. Restore from File → Trash."))
        }
        .confirmationDialog(pending?.title ?? tr("Confirm"), isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { action in
            Button(action.title) {
                if let record {
                    workspace.run(action.title) { workspace in
                        try await workspace.write(action.apply(to: record), reason: action.title)
                    }
                }
            }
        } message: { action in
            if action == .include {
                Text(tr("The material may be selected for future review. Each run still requires approval."))
            } else {
                Text(tr("This creates a new version. Previous records and original files are kept."))
            }
        }
    }

    @ViewBuilder private func source(_ item: Record, _ ref: Reference) -> some View {
        heading(Kind.name(item.kind))
        Text(verbatim: item.content.title).font(.headline).textSelection(.enabled)
        LabeledContent(tr("Space"), value: item.space.title)
        if let time = item.content.occurredMS {
            LabeledContent(tr("Event time"), value: time.instant.formatted(date: .abbreviated, time: .shortened))
            if let zone = item.content.timeZone {
                Text(fmt("Original time zone · %@", zone)).font(.caption).foregroundStyle(.secondary)
            }
        }
        LabeledContent(tr("Recorded time"), value: item.recordedMS.instant.formatted(date: .abbreviated, time: .shortened))
        if ref.fragment != nil {
            Button(tr("Open Whole Item")) { workspace.open(item.ref, reason: tr("Whole item")) }
        }
        if item.content.original != nil {
            Divider()
            heading(tr("Original file"))
            Text(verbatim: item.originalName).textSelection(.enabled)
            Button(tr("Export Original…")) { workspace.exportOriginal(item) }
            if ViewerFile.supportsPreview(item) {
                Button(tr("Quick Look")) { workspace.previewRequest = UUID() }
            }
        }
        if !item.content.links.isEmpty {
            heading(tr("Sources"))
            links(item.content.links)
        }
        Divider()
        heading(tr("Use and editing"))
        if item.agentExcluded {
            Label(tr("Excluded from reviews"), systemImage: "lock")
        }
        if item.revision == latest?.revision, !["run", "artifact", "review"].contains(item.kind) {
            if item.content.fields["locked"] == "true" {
                memoryButton(.unlock)
            } else {
                memoryButton(.lock)
                if item.space != .restricted && item.content.fields["memory"] != "lockedOut" {
                    if item.agentExcluded { memoryButton(.include) }
                    else { memoryButton(.exclude) }
                    if item.content.fields["memory"] != "quarantined" { memoryButton(.quarantine) }
                }
            }
        }
        if item.revision == latest?.revision, ref.fragment == nil,
           item.content.fields["locked"] != "true", !["approval", "org.lifeos.origin-map"].contains(item.kind) {
            Divider()
            Button(tr("Move to Trash…"), role: .destructive) { confirmTrash = true }
                .disabled(!session.liveRuns.isEmpty)
        }
    }

    private func memoryButton(_ action: MemoryAction) -> some View {
        Button(action.title) { pending = action }
    }

    @ViewBuilder private func relations(_ record: Record, _ ref: Reference) -> some View {
        let outgoing = workspace.context.pane == .outgoing
        heading(outgoing ? tr("From this item") : tr("To this item"))
        if inspection.relations.isEmpty && inspection.moreRelations == nil {
            Text(tr("No matching relations.")).foregroundStyle(.secondary)
        }
        ForEach(inspection.relations) { relation in
            if let edge = relation.content.edge {
                VStack(alignment: .leading, spacing: 5) {
                    Label(Kind.predicate(edge.kind), systemImage: outgoing ? "arrow.right" : "arrow.left")
                        .font(.callout.weight(.medium))
                    ReferenceRow(workspace: workspace, ref: outgoing ? edge.to : edge.from,
                                 reason: Kind.predicate(edge.kind))
                    Button(tr("Inspect Relation")) {
                        workspace.open(relation.ref, reason: tr("Inspect Relation"))
                    }
                }
                Divider()
            }
        }
        if let cursor = inspection.moreRelations {
            Button(tr("Load more")) {
                let input = request
                paging = true
                Task { @MainActor in
                    defer { paging = false }
                    do {
                        let page = try await session.store.relationPage(for: ref,
                            direction: outgoing ? .outgoing : .incoming, cursor: cursor)
                        guard input == request else { return }
                        inspection.relations.append(contentsOf: page.items)
                        inspection.moreRelations = page.next
                    } catch { if input == request { issue = userMessage(error) } }
                }
            }.disabled(paging)
        }
        if outgoing {
            Button(tr("Add Relation…")) { workspace.prompt = Prompt(.relate(ref, nil)) }
            if !record.content.links.isEmpty { heading(tr("Sources")); links(record.content.links) }
        } else if !inspection.backlinks.isEmpty {
            heading(tr("Referenced by"))
            links(inspection.backlinks.map(\.ref))
        }
        Button(tr("Show All Connections")) { workspace.changeDestination(.connections) }
    }

    @ViewBuilder private func versions(_ item: Record) -> some View {
        if let match = inspection.relocation, match.status != .exact {
            heading(tr("Latest location"))
            Text(match.status.title).font(.callout)
            links(match.candidates)
            Divider()
        }
        heading(tr("Version History"))
        ForEach(inspection.history, id: \.revision) { revision in
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    workspace.open(revision.ref, reason: tr("Version History"))
                } label: {
                    Text(revision.recordedMS.instant.formatted(date: .abbreviated, time: .standard))
                        .multilineTextAlignment(.leading)
                }.buttonStyle(.link)
                Text(verbatim: revision.reason).font(.callout)
                if item.revision == revision.revision {
                    Label(tr("Open version"), systemImage: "checkmark")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let latest, latest.revision != revision.revision {
                    Button(tr("Compare Changes")) { workspace.prompt = Prompt(.compare(revision, latest)) }
                }
            }
            Divider()
        }
    }

    @ViewBuilder private func verification(_ item: Record, _ ref: Reference) -> some View {
        heading(tr("Integrity"))
        Button(tr("Check Reference and File")) {
            workspace.run(tr("Checking original…")) { _ in
                _ = try await session.store.excerpt(ref, as: .owner)
                if item.content.original != nil { _ = try await session.store.original(ref) }
                if workspace.focus == ref {
                    integrity = tr("Integrity checked. This does not verify a claim.")
                }
            }
        }
        if let integrity { Label(integrity, systemImage: "checkmark.circle").font(.callout) }
        Divider()
        if !inspection.changed.isEmpty {
            heading(tr("Sources with newer versions"))
            links(inspection.changed)
        }
        if let report = inspection.evidence {
            heading(tr("Source review"))
            Text(tr("A source may support, contradict or simply mention a claim."))
                .font(.callout).foregroundStyle(.secondary)
            if report.truncated { InlineIssue(text: tr("The review budget was reached. Some sources remain unchecked.")) }
            if !report.roots.isEmpty { heading(tr("Original sources")); links(report.roots) }
            if !report.counterevidence.isEmpty { heading(tr("Counterevidence")); links(report.counterevidence) }
            if !report.repeatedRoots.isEmpty { heading(tr("Shared sources")); links(report.repeatedRoots) }
            if !report.gaps.isEmpty { heading(tr("Evidence gaps")); links(report.gaps) }
            if !report.cycles.isEmpty {
                heading(tr("Circular references"))
                ForEach(Array(report.cycles.enumerated()), id: \.offset) { index, cycle in
                    DisclosureGroup(fmt("Cycle %lld", index + 1)) { links(cycle) }
                }
            }
            if !report.roots.isEmpty && !item.agentExcluded {
                Button(tr("Review This Evidence…")) {
                    var seen = Set<Reference>()
                    let inputs = (report.roots + report.counterevidence + [ref]).filter { seen.insert($0).inserted }
                    workspace.requestReview(inputs)
                }
            }
        }
        if let impact = inspection.revisionImpact {
            Divider()
            heading(tr("Affected by This Revision"))
            if impact.dependents.isEmpty {
                Text(tr("No dependent records need review for this change."))
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text(tr("These items depend on this source. A change requires review, not automatic correction."))
                    .font(.callout).foregroundStyle(.secondary)
                links(impact.dependents)
            }
            if !impact.findings.isEmpty {
                heading(tr("Findings to Recheck"))
                links(impact.findings)
            }
        }
        if !inspection.impacted.isEmpty {
            DisclosureGroup(tr("All potential dependencies")) {
                links(inspection.impacted)
            }
        }
    }

    private func links(_ refs: [Reference]) -> some View {
        LazyVStack(alignment: .leading, spacing: 7) {
            ForEach(Array(refs.enumerated()), id: \.offset) { _, ref in
                ReferenceRow(workspace: workspace, ref: ref, reason: workspace.context.pane.title)
            }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.headline).accessibilityAddTraits(.isHeader)
    }

    private func inspect(_ input: InspectionRequest) async {
        loading = true
        issue = nil
        integrity = nil
        defer { if input == request { loading = false } }
        do {
            let result = try await input.load(in: session.store)
            if !Task.isCancelled && input == request { inspection = result }
        } catch is CancellationError { }
        catch { if input == request { issue = userMessage(error) } }
    }
}
