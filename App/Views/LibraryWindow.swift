import LifeCore
import QuickLook
import SwiftUI

private struct LoadKey: Equatable {
    let ref: Reference?
    let version: Int
}

struct LibraryWindow: View {
    @Bindable var workspace: Workspace
    let session: OpenLibrary
    @FocusState private var searchFocused: Bool
    @State private var columns: NavigationSplitViewVisibility = .all
    @State private var record: Record?
    @State private var latest: Record?
    @State private var readError: String?
    @State private var quickLook: ViewerFile?
    @State private var previewURL: URL?

    private var key: LoadKey { LoadKey(ref: workspace.focus, version: session.generation) }

    var body: some View {
        VStack(spacing: 0) {
            columnsView
                .modifier(ControlLifecycle(session: session, windowID: workspace.window))
            if !workspace.selection.isEmpty { SelectionBar(workspace: workspace) }
        }
    }

    private var columnsView: some View {
        split
        .navigationSplitViewStyle(.balanced)
        .navigationTitle(session.location.name)
        .searchable(text: $workspace.context.search, placement: .toolbar, prompt: Text(tr("Search library")))
        .searchFocused($searchFocused)
        .onChange(of: workspace.findRequest) { searchFocused = true }
        .toolbar { windowToolbar }
        .onChange(of: workspace.context.inspector) { workspace.context.rememberPosition() }
        .task(id: key) { await load(key) }
        .task(id: session.reminder.active?.id) {
            guard session.reminder.active != nil else { return }
            while !Task.isCancelled {
                await session.reminder.tick(in: session)
                do { try await Task.sleep(for: .seconds(15)) } catch { break }
            }
        }
        .onChange(of: workspace.previewRequest) { preview() }
        .quickLookPreview($previewURL)
        .onChange(of: previewURL) { if previewURL == nil { quickLook = nil } }
    }

    @ViewBuilder private var split: some View {
        if workspace.context.browsing.isSpatial || workspace.context.browsing == .control {
            NavigationSplitView(columnVisibility: $columns) {
                LibrarySidebar(workspace: workspace, session: session)
                    .navigationSplitViewColumnWidth(min: 165, ideal: 190, max: 250)
            } detail: {
                if workspace.context.browsing == .control {
                    ControlCenter(workspace: workspace, session: session)
                } else { readingPane }
            }
        } else {
            NavigationSplitView(columnVisibility: $columns) {
                LibrarySidebar(workspace: workspace, session: session)
                    .navigationSplitViewColumnWidth(min: 165, ideal: 190, max: 250)
            } content: {
                GeometryReader { size in
                    BrowserView(workspace: workspace, session: session)
                        .frame(width: size.size.width, height: size.size.height)
                }
                .navigationSplitViewColumnWidth(min: 205, ideal: 270, max: 410)
            } detail: {
                readingPane
            }
        }
    }

    private var readingPane: some View {
        // Keep the split controller's sizing contract independent of async reader content.
        // On smaller screens the inspector takes the reading pane until the owner closes it.
        GeometryReader { space in
            let show = workspace.context.inspector
            let compact = space.size.width < 640
            let width = compact ? space.size.width : min(320, max(265, space.size.width * 0.34))
            HStack(spacing: 0) {
                detail
                    .frame(width: max(0, space.size.width - (show && !compact ? width + 1 : 0)),
                           height: space.size.height)
                    .clipped()
                    .opacity(show && compact ? 0 : 1)
                    .allowsHitTesting(!show || !compact)
                    .accessibilityHidden(show && compact)
                if show && !compact {
                    Divider().frame(width: 1)
                }
            }
            .overlay(alignment: .trailing) {
                if show {
                    InspectorView(workspace: workspace, session: session, record: record, latest: latest)
                        .frame(width: width, height: space.size.height)
                        .background(.background)
                }
            }
        }
        .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var detail: some View {
        if workspace.context.browsing.isSpatial {
            AtlasView(workspace: workspace, session: session)
        } else if let message = readError {
            ContentUnavailableView(tr("Item unavailable"), systemImage: "exclamationmark.triangle",
                                   description: Text(message))
        } else if let ref = workspace.focus {
            if let record, record.revision == ref.revision {
                if workspace.context.browsing == .connections {
                    NetworkView(workspace: workspace, session: session, root: ref, record: record)
                        .id(ref)
                } else {
                    ReaderView(workspace: workspace, session: session, reference: ref, record: record, latest: latest)
                        .id(ref)
                }
            } else {
                ProgressView(tr("Opening item…"))
            }
        } else if workspace.context.browsing == .overview {
            OverviewView(workspace: workspace, session: session)
        } else {
            ContentUnavailableView {
                Label(workspace.context.browsing.title, systemImage: workspace.context.browsing.symbol)
            } description: {
                Text(tr("Select an item to open it, or drop files here to import them."))
            } actions: {
                Button(tr("Import Files…")) { workspace.chooseImport() }
            }
        }
    }

    @ToolbarContentBuilder private var windowToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { workspace.back() } label: { Label(tr("Back"), systemImage: "chevron.left") }
                .disabled(!workspace.context.canNavigateBack)
                .help(tr("Back"))
            Button { workspace.forward() } label: { Label(tr("Forward"), systemImage: "chevron.right") }
                .disabled(workspace.context.navigation.branches.isEmpty)
                .help(tr("Forward"))
                .contextMenu {
                    ForEach(Array(workspace.context.navigation.branches.enumerated()), id: \.offset) { index, visit in
                        Button { workspace.forward(branch: index) } label: {
                            Label(visit.reason, systemImage: "arrow.triangle.branch")
                        }
                    }
                }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            NewItemMenu(workspace: workspace)
                .disabled(!workspace.canSwitch)
            if let action = workspace.activity {
                ProgressView().controlSize(.small).accessibilityLabel(action).help(action)
            } else if let ref = workspace.focus {
                Button { workspace.collect(workspace.activeSelection) } label: {
                    Label(tr("Add to Selection"), systemImage: "rectangle.stack.badge.plus")
                }
                .help(tr("Add to Selection"))
                .disabled(workspace.activeSelection.allSatisfy(workspace.selection.contains))
                .accessibilityIdentifier("library.collect")
                Menu {
                    ReferenceActions(workspace: workspace, ref: ref)
                    if let record, ViewerFile.supportsPreview(record) {
                        Button(tr("Quick Look")) { preview() }
                    }
                    Button(tr("Save Trail…")) {
                        workspace.prompt = Prompt(.save(Capture(.trail, from: workspace.context)))
                    }
                } label: {
                    Label(tr("More"), systemImage: "ellipsis.circle")
                }
                .help(tr("More"))
            }
            if !session.control.deliveries.isEmpty || !session.control.active.isEmpty {
                Button { workspace.changeDestination(.control) } label: {
                    Label(tr("Agent Control Center"), systemImage: session.control.deliveries.isEmpty
                          ? "progress.indicator" : "hand.raised.fill")
                }
                .help(tr("Agent Control Center"))
                .accessibilityIdentifier("control.activity")
            }
            if workspace.context.browsing != .control {
                Button { workspace.context.inspector.toggle() } label: {
                    Label(tr("Inspector"), systemImage: "sidebar.trailing")
                }
                .help(workspace.context.inspector ? tr("Hide Inspector") : tr("Show Inspector"))
                .accessibilityIdentifier("library.inspector")
            }
        }
    }

    private func load(_ key: LoadKey) async {
        readError = nil
        if record?.revision != key.ref?.revision { record = nil; latest = nil }
        guard let ref = key.ref else { return }
        do {
            let content = try await session.store.read(ref)
            let current = try await session.store.latest(ref)
            try Task.checkCancellation()
            guard self.key == key else { return }
            if content.content.fields["deleted"] == "true" || current.content.fields["deleted"] == "true" { throw LibraryError.deleted }
            record = content
            latest = current
        } catch is CancellationError { }
        catch {
            guard self.key == key else { return }
            record = nil
            latest = nil
            readError = userMessage(error)
        }
    }

    private func preview() {
        guard let record, record.revision == workspace.focus?.revision else { return }
        guard ViewerFile.supportsPreview(record) else {
            workspace.notice = Notice(tr("Quick Look unavailable"), tr("Open the record or export its original instead."))
            return
        }
        workspace.run(tr("Preparing preview…")) { workspace in
            let file = try await ViewerFile.make(for: record, in: session.store)
            guard workspace.focus?.revision == record.revision else { return }
            quickLook = file
            previewURL = file.url
        }
    }
}

private struct LibrarySidebar: View {
    @Bindable var workspace: Workspace
    let session: OpenLibrary

    private var selection: Binding<Destination?> {
        Binding(get: { workspace.context.destination }, set: { item in
            if let item { workspace.changeDestination(item) }
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            List(selection: selection) {
                group(tr("Library"), [.overview, .library, .timeline, .worldTree, .superTimeline, .projects, .boards, .connections])
                group(tr("Research"), [.claims, .bookmarks, .selections, .trails])
                group(tr("Agent"), [.control, .agents, .reviews, .reports])
            }
            .listStyle(.sidebar)
            Divider()
            Menu {
                Button(tr("New Library")) { workspace.create() }
                Button(tr("Open Library Folder…")) { workspace.chooseLibrary() }
                Button(tr("Try a Separate Example")) { workspace.create(sample: true) }
                Menu(tr("Recent Libraries")) { RecentLibraries(workspace: workspace) }
                Divider()
                Button(tr("Export Library…")) { workspace.prompt = Prompt(.exportLibrary) }
                Button(tr("Encrypted Backup…")) { workspace.prompt = Prompt(.backup) }
                Button(tr("Restore from Archive…")) { workspace.chooseArchive() }
                Button(tr("Restore Encrypted Backup…")) { workspace.chooseBackup() }
                Button(tr("Check Library…")) { workspace.prompt = Prompt(.libraryCheck) }
                Divider()
                Button(tr("Manage Extensions…")) { workspace.prompt = Prompt(.extensions) }
                Button(tr("Close Library")) { workspace.closeLibrary() }
            } label: {
                Label(session.location.name, systemImage: session.location.sample ? "book.pages" : "folder")
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            }
            .menuStyle(.borderlessButton)
            .disabled(!workspace.canSwitch)
            .help(tr("Library actions"))
            .accessibilityIdentifier("library.switcher")
            .padding(14)
        }
    }

    private func group(_ title: String, _ destinations: [Destination]) -> some View {
        Section(title) {
            ForEach(destinations) { destination in
                Label(destination == .control ? tr("Control Center") : destination.title, systemImage: destination.symbol)
                    .accessibilityLabel(destination.title)
                    .tag(destination)
                    .accessibilityIdentifier("sidebar.\(destination.rawValue)")
            }
        }
    }
}

private struct OverviewView: View {
    let workspace: Workspace
    let session: OpenLibrary
    @State private var recent: [Record] = []
    @State private var issue: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(tr("Overview")).font(.largeTitle.bold())
                if let issue {
                    Label(issue, systemImage: "exclamationmark.triangle")
                } else if recent.isEmpty {
                    Text(tr("Bring in notes, recordings or documents. You can organize them later."))
                        .foregroundStyle(.secondary)
                    HStack {
                        Button(tr("Import Files…")) { workspace.chooseImport() }.buttonStyle(.borderedProminent)
                        Button(tr("New Note…")) { workspace.prompt = Prompt(.edit(nil, "note")) }
                    }
                } else {
                    Text(tr("Recently changed")).font(.headline)
                    ForEach(recent) { item in
                        ReferenceRow(workspace: workspace, ref: item.ref, reason: tr("Recently changed"))
                    }
                }
            }
            .padding(32).frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: session.generation) {
            do { recent = try await session.store.list(limit: 8); issue = nil }
            catch { issue = userMessage(error) }
        }
    }
}
