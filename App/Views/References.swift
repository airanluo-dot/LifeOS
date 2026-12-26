import LifeCore
import SwiftUI

struct ReferenceActions: View {
    let workspace: Workspace
    let ref: Reference
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button { workspace.open(ref, reason: tr("Open")) } label: {
            Label(tr("Open"), systemImage: "arrow.up.forward")
        }
        Button {
            if let session = workspace.session {
                openWindow(value: WindowSeed(copy: session.location.id, focus: ref))
            }
        } label: {
            Label(tr("Open in New Window"), systemImage: "macwindow.badge.plus")
        }
        Button { workspace.copy(ref) } label: {
            Label(tr("Copy Fixed Link"), systemImage: "link")
        }
        Button(tr("Copy Link to Latest Item")) { workspace.copy(ref.latest) }
        if ref.fragment == nil {
            Button(tr("Locate in World Tree")) {
                Task { await workspace.locate(ref, in: .worldTree) }
            }
            Button(tr("Locate in Super Timeline")) {
                Task { await workspace.locate(ref, in: .superTimeline) }
            }
            Button(tr("Move to Folder…")) { workspace.prompt = Prompt(.organize(.move([ref]))) }
        }
        Divider()
        if workspace.selection.contains(ref) {
            Button(tr("Remove from Selection")) { workspace.context.basket.remove(ref) }
        } else {
            Button { workspace.collect([ref]) } label: {
                Label(tr("Add to Selection"), systemImage: "rectangle.stack.badge.plus")
            }
        }
        Button {
            workspace.prompt = Prompt(.save(Capture(.bookmark, from: workspace.context, at: ref)))
        } label: {
            Label(tr("Bookmark…"), systemImage: "bookmark")
        }
        Button { workspace.prompt = Prompt(.relate(ref, nil)) } label: {
            Label(tr("Add Relation…"), systemImage: "link.badge.plus")
        }
        if let pinned = workspace.pinnedSource, pinned != ref {
            Button(tr("Link from Pinned Item…")) { workspace.prompt = Prompt(.relate(pinned, ref)) }
        }
        Button(workspace.pinnedSource == ref ? tr("Unpin Starting Point") : tr("Pin Starting Point")) {
            workspace.pinnedSource = workspace.pinnedSource == ref ? nil : ref
        }
    }
}

struct ReferenceRow: View {
    let workspace: Workspace
    let ref: Reference
    let reason: String
    var index: Int?
    var destination: Destination?
    @State private var label: ReferenceLabel?

    var body: some View {
        Button {
            workspace.open(ref, reason: reason, as: destination)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                if let index {
                    Text(verbatim: "[\(index + 1)]").font(.callout.monospacedDigit())
                        .foregroundStyle(.tint)
                } else {
                    Image(systemName: label?.symbol ?? "link")
                        .foregroundStyle(.secondary).frame(width: 18)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: label?.title ?? tr("Loading…"))
                        .multilineTextAlignment(.leading)
                        .lineLimit(3)
                    if let label {
                        Text(verbatim: label.subtitle).font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading).lineLimit(2)
                    }
                }
                Spacer(minLength: 2)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(tr("Open the referenced location"))
        .accessibilityIdentifier("reference.open.\(label?.symbol ?? "pending")")
        .contextMenu { ReferenceActions(workspace: workspace, ref: ref) }
        .task(id: ref) {
            let loaded = await workspace.label(for: ref)
            if !Task.isCancelled { label = loaded }
        }
    }
}

struct SelectionBar: View {
    @Bindable var workspace: Workspace
    @State private var expanded = false

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                Button { expanded.toggle() } label: {
                    Label(fmt("Selection · %lld", workspace.selection.count), systemImage: "rectangle.stack")
                }
                .accessibilityIdentifier("selection.list")
                .popover(isPresented: $expanded, arrowEdge: .top) {
                    SelectionEditor(workspace: workspace, expanded: $expanded)
                }
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(workspace.selection, id: \.self) { ref in
                            CollectedChip(workspace: workspace, ref: ref)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .frame(maxWidth: .infinity)
                Button {
                    workspace.prompt = Prompt(.save(Capture(.selection, from: workspace.context)))
                } label: {
                    Label(tr("Save Selection…"), systemImage: "square.and.arrow.down")
                }
                .labelStyle(.iconOnly).help(tr("Save Selection…"))
                Button(tr("Review Evidence…")) { workspace.requestReview() }
                    .buttonStyle(.borderedProminent)
                    .disabled(workspace.review.isActive)
                    .accessibilityIdentifier("selection.review")
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
        }
        .background(.bar)
    }
}

private struct CollectedChip: View {
    let workspace: Workspace
    let ref: Reference
    @State private var label: ReferenceLabel?

    var body: some View {
        HStack(spacing: 5) {
            Button {
                workspace.open(ref, reason: tr("Selection"))
            } label: {
                Label(label?.title ?? tr("Loading…"), systemImage: label?.symbol ?? "link")
                    .lineLimit(1).frame(maxWidth: 155)
            }
            .help(label?.subtitle ?? tr("Open"))
            .accessibilityIdentifier("selection.entry.\(label?.symbol ?? "pending")")
            Button { workspace.context.basket.remove(ref) } label: {
                Label(tr("Remove from Selection"), systemImage: "xmark.circle.fill")
                    .labelStyle(.iconOnly)
            }
            .foregroundStyle(.secondary)
        }
        .font(.callout).buttonStyle(.plain)
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(.quaternary, in: Capsule())
        .task(id: ref) { label = await workspace.label(for: ref) }
    }
}

private struct SelectionEditor: View {
    @Bindable var workspace: Workspace
    @Binding var expanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(tr("Selection")).font(.headline)
                Spacer()
                Button { workspace.context.basket.undo() } label: {
                    Label(tr("Undo Selection Change"), systemImage: "arrow.uturn.backward")
                }.disabled(!workspace.context.basket.canUndo)
                Button { workspace.context.basket.redo() } label: {
                    Label(tr("Redo Selection Change"), systemImage: "arrow.uturn.forward")
                }.disabled(!workspace.context.basket.canRedo)
            }
            .labelStyle(.iconOnly)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(workspace.selection.enumerated()), id: \.element) { index, ref in
                        HStack {
                            ReferenceRow(workspace: workspace, ref: ref, reason: tr("Selection"), index: index)
                            Button { workspace.context.basket.move(from: index, to: index - 1) } label: {
                                Label(tr("Move up"), systemImage: "chevron.up")
                            }.disabled(index == 0)
                            Button { workspace.context.basket.move(from: index, to: index + 1) } label: {
                                Label(tr("Move down"), systemImage: "chevron.down")
                            }.disabled(index + 1 >= workspace.selection.count)
                            Button { workspace.context.basket.remove(ref) } label: {
                                Label(tr("Remove from Selection"), systemImage: "minus.circle")
                            }
                        }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                    if !workspace.context.basket.excluded.isEmpty {
                        Divider()
                        Text(tr("Excluded")).font(.headline)
                        ForEach(workspace.context.basket.excluded, id: \.self) { ref in
                            HStack {
                                ReferenceRow(workspace: workspace, ref: ref, reason: tr("Excluded"))
                                Button(tr("Put Back")) { workspace.collect([ref]) }
                            }
                        }
                    }
                }
            }
            Divider()
            HStack {
                Button(tr("Clear Selection")) { expanded = false; workspace.context.basket.clear() }
                Spacer()
                Button(tr("Done")) { expanded = false }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16).frame(width: 395, height: 360)
    }
}
