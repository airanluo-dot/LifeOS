import SwiftUI
import LifeCore

struct FolderSheet: View {
    let workspace: Workspace
    let intent: FolderIntent
    @State private var tree: WorldTree?
    @State private var target: Reference?
    @State private var options: [AtlasItem] = []
    @State private var title = ""
    @State private var space = Space.personal
    @State private var query = ""
    @State private var matches = AtlasMatches()
    @State private var issue: String?
    @State private var original: UUID?

    private var action: String {
        switch intent {
        case .new: tr("New Folder")
        case .rename: tr("Rename Folder")
        case .move, .reparent: tr("Move to Folder")
        }
    }

    private var isMove: Bool { switch intent { case .move, .reparent: true; default: false } }
    private var isRename: Bool { if case .rename = intent { true } else { false } }
    private var ready: Bool {
        guard tree != nil, issue == nil else { return false }
        if case .move(let refs) = intent {
            return refs.contains { tree?.item($0.object)?.parent != target?.object }
        }
        if case .reparent(let ref, _) = intent { return tree?.item(ref.object)?.parent != target?.object }
        return !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ActionSheetBody(action, confirm: isMove ? tr("Move") : tr("Save"), enabled: ready) {
            guard let session = workspace.session, let tree, original == session.location.id else {
                throw WorkspaceError.stale
            }
            try await workspace.commitFolder(intent, title: title, target: target, space: space,
                                             in: session, snapshot: tree)
        } content: {
            if let issue { InlineIssue(text: issue) }
            else if let tree {
                if !isMove {
                    HStack {
                        TextField(tr("Folder name"), text: $title).textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("folder.name")
                        if !isRename { SpacePicker(space: $space).fixedSize() }
                    }
                }
                if !isRename {
                    TextField(tr("Find a folder"), text: $query).textFieldStyle(.roundedBorder)
                    List {
                        if query.isEmpty {
                            location(nil, title: workspace.session?.location.name ?? tr("Library"), path: nil)
                        }
                        ForEach(matches.rows) { item in
                            let lineage = tree.ancestors(of: item.id, limit: 3).map(\.title)
                            location(item.ref, title: item.title, path: lineage.joined(separator: " › "))
                        }
                        if matches.canContinue {
                            Button(tr("Load more")) { Task { await matches.advance() } }
                        }
                    }
                    .frame(height: 216)
                    .disabled(matches.searching)
                    .overlay {
                        if matches.searching { ProgressView().controlSize(.small) }
                        else if matches.rows.isEmpty && !query.isEmpty { ContentUnavailableView.search(text: query) }
                    }
                    .task(id: query) { await matches.restart(in: .hierarchy(options), matching: query) }
                    .onDisappear { matches.cancel() }
                    Text(tr("Folder placement does not change an item’s access restrictions."))
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else { ProgressView(tr("Opening library…")) }
        }
        .task { await prepare() }
    }

    private func location(_ ref: Reference?, title: String, path: String?) -> some View {
        Button {
            target = ref
        } label: {
            HStack {
                Image(systemName: ref == nil ? "tray.full" : "folder").foregroundStyle(.tint)
                VStack(alignment: .leading) {
                    Text(verbatim: title).lineLimit(1)
                    if let path, !path.isEmpty { Text(verbatim: path).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer()
                if ref == target { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(ref == target ? [.isSelected] : [])
    }

    private func prepare() async {
        guard let session = workspace.session else { return }
        original = session.location.id
        do {
            let data = try await session.store.atlasItems()
            let intent = self.intent
            let prepared = try await Task.detached(priority: .userInitiated) {
                let world = try WorldTree(data)
                let refs: [Reference]
                switch intent {
                case let .rename(ref), let .reparent(ref, _): refs = [ref]
                case let .move(items), let .new(_, items): refs = items
                }
                guard refs.allSatisfy({ world.item($0.object)?.ref == $0 }) else { throw WorkspaceError.stale }
                var forbidden = Set(refs.map(\.object))
                var stack = Array(forbidden)
                while let next = stack.popLast() {
                    for child in world.children[next] ?? [] where forbidden.insert(child).inserted { stack.append(child) }
                }
                return (world, data.filter { $0.kind == "folder" && !forbidden.contains($0.id) })
            }.value
            try Task.checkCancellation()
            switch self.intent {
            case let .new(ref, _):
                if let ref {
                    guard let item = prepared.0.item(ref.object), item.ref == ref else { throw WorkspaceError.stale }
                    target = ref
                    space = item.space
                }
            case let .rename(ref): title = prepared.0.item(ref.object)?.title ?? ""
            case let .reparent(_, into):
                guard prepared.1.contains(where: { $0.ref == into }) else { throw LibraryError.invalidLink }
                target = into
            case let .move(refs):
                let source = refs.first.flatMap { prepared.0.item($0.object)?.parent }
                target = prepared.0.item(source)?.ref
            }
            tree = prepared.0
            options = prepared.1
        } catch is CancellationError { }
        catch { issue = userMessage(error) }
    }
}

struct FolderContents: View {
    let workspace: Workspace
    let session: OpenLibrary
    let record: Record
    let historical: Bool
    @State private var children: [Reference] = []
    @State private var issue: String?
    @State private var limit = 60

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !historical {
                Button {
                    workspace.changeDestination(.worldTree)
                    workspace.atlasCommand = AtlasCommand(.focus(record.id))
                } label: { Label(tr("Focus Branch"), systemImage: "tree") }
                HStack {
                    Button(tr("New Folder…")) { workspace.requestFolder(under: record.ref) }
                    Button(tr("Import Here…")) { workspace.chooseImport(under: record.ref) }
                }
                Menu(tr("Organize")) {
                    Button(tr("Rename Folder…")) { workspace.prompt = Prompt(.organize(.rename(record.ref))) }
                    Button(tr("Move to Folder…")) { workspace.prompt = Prompt(.organize(.move([record.ref]))) }
                }.fixedSize()
            }
            Divider()
            if !historical && children.count < record.content.links.count && issue == nil {
                Label(tr("This folder has items in Trash. Restore and move them before removing the folder."),
                      systemImage: "trash").font(.callout).foregroundStyle(.secondary)
            }
            if let issue { InlineIssue(text: issue) }
            else if children.isEmpty && record.content.links.isEmpty {
                Text(tr("This folder is empty.")).foregroundStyle(.secondary)
            } else {
                Text(historical ? tr("Items at this version") : fmt("%lld items", children.count)).font(.headline)
                ForEach(children.prefix(limit), id: \.self) { ref in
                    ReferenceRow(workspace: workspace, ref: ref, reason: tr("Folder"))
                }
                if children.count > limit { Button(tr("Load more")) { limit += 60 } }
            }
        }.task(id: session.generation) {
            do {
                if historical { children = record.content.links }
                else { children = try await session.store.atlasItems().filter { $0.parent == record.id }.map(\.ref) }
                issue = nil
            } catch { issue = userMessage(error) }
        }
    }
}
