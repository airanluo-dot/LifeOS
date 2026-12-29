import LifeCore
import SwiftUI

struct LibraryCommands: Commands {
    @FocusedValue(\.workspace) private var workspace
    @Environment(\.openWindow) private var openWindow

    private var ready: Bool { workspace?.canSwitch == true }
    private var opened: Bool { ready && workspace?.session != nil }
    private var focused: Bool { opened && workspace?.focus != nil }

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button(tr("New Library")) { workspace?.create() }
                .disabled(!ready)
            Button(tr("Open Library…")) { workspace?.chooseLibrary() }
                .keyboardShortcut("o")
                .disabled(!ready)
            if let workspace {
                Menu(tr("Recent Libraries")) { RecentLibraries(workspace: workspace) }
                    .disabled(!ready || workspace.shelf.locations.isEmpty)
            }
            Button(tr("Try a Separate Example")) { workspace?.create(sample: true) }
                .accessibilityIdentifier("library.example")
                .disabled(!ready)
            Button(tr("Close Library")) { workspace?.closeLibrary() }
                .disabled(!opened)
            Button(tr("Trash…")) { workspace?.prompt = Prompt(.trash) }
                .disabled(!opened)
            Button(tr("Encrypted Backup…")) { workspace?.prompt = Prompt(.backup) }
                .disabled(!opened)
            Button(tr("Restore Encrypted Backup…")) { workspace?.chooseBackup() }
                .disabled(!ready)
            Button(tr("Fork or Combine Libraries…")) { workspace?.chooseArchives() }
                .disabled(!ready)
            Button(tr("Restore from Archive…")) { workspace?.chooseArchive() }
                .disabled(!ready)
            Divider()
            Button(tr("New Folder…")) { workspace?.requestFolder() }
                .keyboardShortcut("n", modifiers: [.command, .option, .shift])
                .disabled(!opened)
            Button(tr("New Note…")) { workspace?.requestRecord("note") }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!opened)
            Button(tr("Import Files…")) { workspace?.chooseImport() }
                .keyboardShortcut("i")
                .disabled(!ready)
            Button(tr("Export Library…")) { workspace?.prompt = Prompt(.exportLibrary) }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!opened)
            Button(tr("Open in New Window")) {
                if let session = workspace?.session {
                    openWindow(value: WindowSeed(copy: session.location.id, focus: workspace?.focus))
                }
            }
            .keyboardShortcut("o", modifiers: [.command, .option])
            .disabled(!focused)
        }
        CommandGroup(after: .toolbar) {
            Button(tr("World Tree")) { workspace?.changeDestination(.worldTree) }
                .keyboardShortcut("1", modifiers: [.option, .command])
                .disabled(!opened)
            Button(tr("Super Timeline")) { workspace?.changeDestination(.superTimeline) }
                .keyboardShortcut("2", modifiers: [.option, .command])
                .disabled(!opened)
            Button(tr("Agent Control Center")) { workspace?.changeDestination(.control) }
                .keyboardShortcut("3", modifiers: [.option, .command])
                .disabled(!opened)
            if let workspace, workspace.context.browsing.isSpatial {
                Button(tr("Zoom In")) { workspace.atlasCommand = AtlasCommand(.zoomIn) }
                    .keyboardShortcut("=", modifiers: .command)
                Button(tr("Zoom Out")) { workspace.atlasCommand = AtlasCommand(.zoomOut) }
                    .keyboardShortcut("-", modifiers: .command)
                Button(tr("Fit to Window")) { workspace.atlasCommand = AtlasCommand(.fit) }
                    .keyboardShortcut("0", modifiers: .command)
            }
            Divider()
            Button(tr("Search Library")) { workspace?.findRequest = UUID() }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(!opened)
            Button(workspace?.context.inspector == true ? tr("Hide Inspector") : tr("Show Inspector")) {
                workspace?.context.inspector.toggle()
            }
            .keyboardShortcut("i", modifiers: [.command, .control])
            .disabled(!opened || workspace?.context.browsing == .control)
        }
        CommandMenu(tr("Agent")) {
            Button(tr("New Agent…")) { workspace?.openControl(.newAgent) }
                .keyboardShortcut("a", modifiers: [.command, .option, .shift])
                .disabled(!opened)
            Button(tr("New Workflow…")) { workspace?.openControl(.newWorkflow) }
                .keyboardShortcut("w", modifiers: [.command, .option, .shift])
                .disabled(!opened)
            Button(tr("Import Definitions…")) { workspace?.openControl(.importFile) }
                .disabled(!opened)
            Divider()
            Button(tr("Pause Running Tasks")) {
                guard let control = workspace?.session?.control else { return }
                Task { await control.pauseAll() }
            }
            .keyboardShortcut(".", modifiers: [.command, .option])
            .disabled(workspace?.session?.control.active.isEmpty != false)
        }
        CommandMenu(tr("Navigate")) {
            Button(tr("Back")) { workspace?.back() }
                .keyboardShortcut("[")
                .disabled(!opened || workspace?.context.canNavigateBack != true)
            Button(tr("Forward")) { workspace?.forward() }
                .keyboardShortcut("]")
                .disabled(!opened || workspace?.context.navigation.branches.isEmpty != false)
            Button(tr("Open LifeOS Link…")) { workspace?.prompt = Prompt(.pasteLink) }
                .keyboardShortcut("l")
                .disabled(!opened)
            Button(tr("Copy Fixed Link")) {
                if let ref = workspace?.focus { workspace?.copy(ref) }
            }
            .keyboardShortcut("c", modifiers: [.command, .option])
            .disabled(!focused)
            Button(tr("Bookmark…")) {
                if let workspace { workspace.prompt = Prompt(.save(Capture(.bookmark, from: workspace.context))) }
            }
            .keyboardShortcut("d")
            .disabled(!focused)
            Button(tr("Save Trail…")) {
                if let workspace { workspace.prompt = Prompt(.save(Capture(.trail, from: workspace.context))) }
            }
            .disabled(!focused)
        }
        CommandMenu(tr("Selection")) {
            Button(tr("Add to Selection")) {
                if let workspace { workspace.collect(workspace.activeSelection) }
            }
            .keyboardShortcut("k", modifiers: [.command, .shift])
            .disabled(!opened || workspace?.activeSelection.isEmpty != false)
            Button(tr("Undo Selection Change")) { workspace?.context.basket.undo() }
                .keyboardShortcut("z", modifiers: [.command, .option])
                .disabled(!opened || workspace?.context.basket.canUndo != true)
            Button(tr("Redo Selection Change")) { workspace?.context.basket.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift, .option])
                .disabled(!opened || workspace?.context.basket.canRedo != true)
            Button(tr("Save Selection…")) {
                if let workspace { workspace.prompt = Prompt(.save(Capture(.selection, from: workspace.context))) }
            }
            .disabled(!opened || workspace?.selection.isEmpty != false)
            Button(tr("Review Evidence…")) { workspace?.requestReview() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!opened || workspace?.selection.isEmpty != false)
            Button(tr("Review as a Group…")) {
                if let workspace { workspace.prompt = Prompt(.batch(workspace.selection)) }
            }
            .keyboardShortcut("r", modifiers: [.command, .option, .shift])
            .disabled(!opened || !(2...64).contains(workspace?.selection.count ?? 0))
            Divider()
            Button(tr("Manage Extensions…")) { workspace?.prompt = Prompt(.extensions) }
                .disabled(!opened)
        }
    }
}

struct RecentLibraries: View {
    let workspace: Workspace
    var body: some View {
        if !workspace.shelf.locations.isEmpty {
            Divider()
            ForEach(workspace.shelf.locations) { location in
                Button {
                    workspace.reopen(location.id)
                } label: {
                    Label(locationLabel(location), systemImage: location.sample ? "book.pages" : "folder")
                }
                .disabled(location.id == workspace.session?.location.id)
            }
        }
    }

    private func locationLabel(_ location: LibraryLocation) -> String {
        let repeated = workspace.shelf.locations.filter { $0.name == location.name }.count > 1
        return repeated ? "\(location.name) · \(location.id.uuidString.prefix(5))" : location.name
    }
}

struct NewItemMenu: View {
    let workspace: Workspace
    var body: some View {
        Menu {
            ForEach(Kind.writable, id: \.self) { kind in
                Button {
                    workspace.requestRecord(kind)
                } label: {
                    Label(Kind.name(kind), systemImage: Kind.symbol(kind))
                }
            }
            Divider()
            Button { workspace.requestFolder() } label: {
                Label(tr("New Folder…"), systemImage: "folder.badge.plus")
            }
            Button { workspace.chooseImport() } label: {
                Label(tr("Import Files…"), systemImage: "square.and.arrow.down")
            }
        } label: {
            Label(tr("New Item"), systemImage: "plus")
        }
        .help(tr("Create a record or import files"))
        .accessibilityIdentifier("library.new")
    }
}
