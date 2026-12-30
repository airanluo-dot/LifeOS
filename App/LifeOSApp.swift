import AppKit
import SwiftUI

/// Give active schedulers a chance to journal interruption before a normal
/// Quit. A crash still relies on the reserved receipts and explicit recovery.
@MainActor
final class LifeOSApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var shelf: LibraryShelf?
    private var terminating = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        guard let hosts = shelf?.openControlSessions, !hosts.isEmpty else { return .terminateNow }
        terminating = true
        Task { @MainActor in
            for host in hosts { await host.shutdown() }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct LifeOSApp: App {
    @NSApplicationDelegateAdaptor(LifeOSApplicationDelegate.self) private var delegate
    @State private var shelf = LibraryShelf()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) private var openWindow
    @State private var checkedLaunch = false

    var body: some Scene {
        WindowGroup(id: "workspace", for: WindowSeed.self) { $seed in
            LifeWindow(shelf: shelf, seed: seed)
        }
        .defaultSize(width: 1180, height: 790)
        .defaultLaunchBehavior(.presented)
        .onChange(of: scenePhase, initial: true) { _, phase in
            // Restoration can yield no visible scene after a force quit. Give AppKit the first
            // opportunity, then ask the original WindowGroup to open once on initial activation.
            delegate.shelf = shelf
            guard phase == .active, !checkedLaunch else { return }
            checkedLaunch = true
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(700))
                if NSApp.isActive && !NSApp.windows.contains(where: {
                    $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized)
                }) {
                    openWindow(id: "workspace")
                }
            }
        }
        .commands {
            SidebarCommands()
            LibraryCommands()
        }
        Settings { AppearanceSettings() }
    }
}

private struct WorkspaceKey: FocusedValueKey {
    typealias Value = Workspace
}

extension FocusedValues {
    var workspace: Workspace? {
        get { self[WorkspaceKey.self] }
        set { self[WorkspaceKey.self] = newValue }
    }
}

private struct LifeWindow: View {
    @AppStorage("LifeOSAppearance") private var appearance = LibraryAppearance.system
    @SceneStorage("lifeos.window.id") private var previousWindow = ""
    @Environment(\.scenePhase) private var scenePhase
    @State private var workspace: Workspace
    @State private var hovering = false
    let seed: WindowSeed?

    init(shelf: LibraryShelf, seed: WindowSeed?) {
        self.seed = seed
        _workspace = State(initialValue: Workspace(shelf: shelf))
    }

    var body: some View {
        @Bindable var model = workspace
        Group {
            if !model.started {
                ProgressView(tr("Opening library…"))
            } else if let session = model.session {
                LibraryWindow(workspace: workspace, session: session)
                    .id(session.location.id)
            } else {
                WelcomeView(workspace: workspace)
            }
        }
        .frame(minWidth: 730, minHeight: 500)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(appearance.scheme)
        .focusedSceneValue(\.workspace, workspace)
        .sheet(item: $model.prompt) { prompt in
            WorkspaceSheet(workspace: workspace, prompt: prompt)
        }
        .alert(item: $model.notice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.detail),
                  dismissButton: .default(Text(tr("OK"))))
        }
        .overlay {
            if hovering {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(.tint, lineWidth: 3)
                    .padding(8)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard workspace.canSwitch, workspace.hasFolderDestination, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            workspace.stage(urls, under: workspace.focusedFolder?.ref)
            return true
        } isTargeted: { hovering = $0 }
        .onOpenURL { workspace.receive($0) }
        .task {
            await workspace.start(seed: seed, restoredWindow: UUID(uuidString: previousWindow))
            previousWindow = workspace.window.uuidString
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { workspace.persistSoon() }
        }
        .onDisappear {
            workspace.persistSoon()
            if workspace.review.isActive {
                let review = workspace.review
                Task { try? await review.revoke() }
            }
        }
    }
}

private struct WelcomeView: View {
    @Bindable var workspace: Workspace

    var body: some View {
        VStack(spacing: 22) {
            VStack(spacing: 10) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().scaledToFit()
                    .frame(width: 104, height: 104)
                    .accessibilityHidden(true)
                Text(verbatim: "LifeOS").font(.largeTitle.bold())
                Text(tr("Keep your sources together. Follow a thought back to its origin."))
                    .font(.title3).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            VStack(spacing: 10) {
                Button { workspace.chooseImport() } label: {
                    Label(tr("Import Files…"), systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("welcome.import")
                Menu {
                    Button(tr("Open Library Folder…")) { workspace.chooseLibrary() }
                    Button(tr("Restore from Archive…")) { workspace.chooseArchive() }
                    Button(tr("Restore Encrypted Backup…")) { workspace.chooseBackup() }
                    RecentLibraries(workspace: workspace)
                } label: {
                    Label(tr("Open Library"), systemImage: "folder")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .frame(maxWidth: .infinity, minHeight: 30)
                .background(.quaternary, in: Capsule())
                .contentShape(Capsule())
                Button { workspace.create(sample: true) } label: {
                    Label(tr("Try a Separate Example"), systemImage: "book.pages")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("welcome.example")
            }
            .controlSize(.large)
            .frame(width: 290)
            .disabled(!workspace.canSwitch)
            if let action = workspace.activity {
                ProgressView(action).controlSize(.small)
            } else {
                Text(tr("You can also drop files here. Originals are copied, never moved."))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(32)
    }
}
