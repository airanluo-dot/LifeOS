import Foundation
import LifeCore

/// Ephemeral, owner-only view state, never an authorization or an alternative file index.
/// WindowContext stores it as an optional so windows written before the two modes still decode.
struct AtlasState: Codable, Equatable, Sendable {
    var tree = TreeViewport()
    var timeline = ChronologyViewport()
    var recorded = false
    var collapsed = Set<UUID>()
    var scope: UUID?
    var treeList = false
    var timeList = false
    var showFoldersInTime = false

    mutating func reveal(_ id: UUID, in world: WorldTree) {
        let ancestors = world.ancestors(of: id)
        if let scope, scope != id && !ancestors.contains(where: { $0.id == scope }) { self.scope = nil }
        collapsed.subtract(ancestors.map(\.id))
    }

    mutating func focus(_ id: UUID?, in world: WorldTree) {
        scope = world.item(id)?.kind == "folder" ? id : nil
        if let scope { collapsed.remove(scope) }
        tree.fit()
    }

    mutating func toggle(_ id: UUID, in world: WorldTree) {
        guard id != scope, (world.descendants[id] ?? 0) > 0 else { return }
        if !collapsed.insert(id).inserted { collapsed.remove(id) }
    }
}

enum AtlasAction: Equatable, Sendable {
    case zoomIn, zoomOut, fit, root, reverse, toggleList
    case zoom(Double, CGPoint), wheelZoom(Double, CGPoint)
    case pan(CGSize)
    case reveal(UUID), locate(Reference), crossReference(Reference), focus(UUID), fold(UUID)
    case select(Reference, extending: Bool), open(Reference), collect(Reference)
    case newEvent(Int64), newNote(Reference?)
    case newFolder(Reference?), rename(Reference), move(Reference), importInto(Reference)
    case moveTo(Reference, Reference), next(Int), clear

    /// UUID-only commands navigate the hierarchy. Any action on material carries
    /// the immutable reference the user saw, including both ends of a drag.
    var pins: [Reference] {
        switch self {
        case .locate(let ref), .crossReference(let ref), .select(let ref, _), .open(let ref),
             .collect(let ref), .rename(let ref), .move(let ref), .importInto(let ref): [ref]
        case .moveTo(let source, let target): [source, target]
        case .newFolder(let parent), .newNote(let parent): parent.map { [$0] } ?? []
        default: []
        }
    }
}

struct AtlasCommand: Equatable, Identifiable {
    let id = UUID()
    let action: AtlasAction
    init(_ action: AtlasAction) { self.action = action }
}

/// A single immutable owner snapshot and its orderings, prepared off the main actor.
struct AtlasCatalog: Sendable {
    let world: WorldTree
    let events: Chronology
    let recorded: Chronology
    let allDates: Chronology
    let allRecorded: Chronology
    let folders: Int

    init(items: [AtlasItem]) throws {
        world = try WorldTree(items)
        try Task.checkCancellation()
        events = Chronology(items: items, includeFolders: false)
        folders = items.count - events.items.count
        try Task.checkCancellation()
        recorded = events.byRecordingTime()
        try Task.checkCancellation()
        allDates = folders == 0 ? events : Chronology(items: items)
        try Task.checkCancellation()
        allRecorded = folders == 0 ? recorded : allDates.byRecordingTime()
    }

    func axis(for state: AtlasState) -> Chronology {
        if state.showFoldersInTime { return state.recorded ? allRecorded : allDates }
        return state.recorded ? recorded : events
    }
}

enum AtlasSample {
    /// Only the explicitly requested example receives this organization. Do not refile an existing library.
    static func organize(_ store: Library) async throws -> UUID {
        let items = try await store.atlasItems()
        let files = items.filter { ["audio", "pdf"].contains($0.kind) }.map(\.ref)
        let planning = items.filter { ["plan", "claim"].contains($0.kind) }.map(\.ref)
        let privateItems = items.filter { $0.space == .restricted }.map(\.ref)
        guard files.count == 2, planning.count == 2, privateItems.count == 1,
              items.count == 5, items.allSatisfy({ $0.parent == nil }) else { throw LibraryError.conflict }
        let course = try await store.createFolder(title: tr("Course Materials"), children: files, space: .study)
        let start = items.first(where: { $0.kind == "audio" })?.occurredMS ?? 1_782_864_000_000
        // These are actual records only in the opt-in sample. Equal instants exercise lateral branching.
        let entries: [(Int64, String, String)] = [
            (0, "课前提问", "哪些因素会影响一周内的复习频率？"),
            (0, "课程提纲", "整理课堂的三个要点，并给每个要点找一个例子。"),
            (0, "小组讨论", "将上一节课的笔记与练习题相互对照。"),
            (0, "阅读清单", "挑选一篇参考资料，记录仍不确定的地方。"),
            (1, "练习记录", "重做课堂例题，单独标出跳过的步骤。"),
            (3, "复习卡片", "把关键概念做成问答卡，每张只保留一个问题。"),
            (7, "第一次回顾", "核对本周还记得哪些内容，哪些需要重读。"),
            (14, "整理错题", "按出错原因归类，给每种错误写一条提示。"),
            (25, "月度小结", "比较两次练习的笔记，记录仍有分歧的解释。"),
            (52, "阅读分享", "用一页提纲向同学解释本月的阅读主题。"),
            (87, "阶段检查", "回到课程提纲，核对自己的理解是否改变。"),
            (125, "期末整理", "为课程文件和课堂笔记整理一份目录。")
        ]
        let journal = try await store.commit(entries.map { days, title, body in
            .create(kind: "event", space: .study, content: Content(title: title, text: body,
                fields: ["origin": "synthetic"], occurredMS: start + days * 86_400_000, timeZone: "Asia/Shanghai"))
        }, reason: "Add dated entries to the isolated example")
        let sessions = try await store.createFolder(title: tr("Study Journal"), children: journal.map(\.ref), space: .study)
        try await store.createFolder(title: tr("Learning"), children: [course.ref, sessions.ref], space: .study)
        try await store.createFolder(title: tr("Weekly Review"), children: planning)
        try await store.createFolder(title: tr("Personal Notes"), children: privateItems, space: .restricted)
        return sessions.id
    }
}

enum FolderIntent: Sendable {
    case new(parent: Reference?, grouping: [Reference])
    case move([Reference])
    case reparent(Reference, Reference)
    case rename(Reference)
}

@MainActor
extension Workspace {
    func requestFolder(under folder: Reference? = nil, grouping refs: [Reference] = []) {
        guard canSwitch, session != nil else { return }
        guard folder != nil || hasFolderDestination else { notice = Notice(WorkspaceError.stale); return }
        let scope = focusedFolder?.ref
        let target = folder ?? scope.flatMap { refs.contains($0) ? nil : $0 }
        prompt = Prompt(.organize(.new(parent: target, grouping: refs)))
    }

    /// Opening content pushes a real reader visit after the current spatial selection.
    /// No saved citation or active collection is reinterpreted when a file is moved.
    func openAtlasItem(_ ref: Reference) {
        guard let session else { return }
        let scene = context.browsing
        Task { @MainActor in
            do {
                if scene.isSpatial, context.navigation.current?.ref != ref || context.navigation.current?.view != scene.rawValue {
                    try await visit(ref, reason: scene.title, as: scene)
                }
                guard self.session === session else { return }
                try await visit(ref, reason: tr("Open"), as: .library)
            } catch { notice = Notice(error) }
        }
    }

    func commitFolder(_ intent: FolderIntent, title: String, target: Reference?, space: Space,
                      in current: OpenLibrary, snapshot: WorldTree) async throws {
        guard session === current else { throw WorkspaceError.changedLibrary }
        func parents(_ refs: [Reference]) throws -> [Reference] {
            try Array(Set(refs.compactMap { ref in
                guard let row = snapshot.item(ref.object), row.ref == ref else { throw WorkspaceError.stale }
                guard let parent = row.parent else { return nil }
                guard let target = snapshot.item(parent) else { throw WorkspaceError.stale }
                return target.ref
            }))
        }
        let revealed: Reference?
        switch intent {
        case let .new(_, children):
            let folder = try await current.store.createFolder(title: title, under: target, children: children,
                                                               space: space, expecting: parents(children))
            revealed = folder.ref
        case let .rename(ref):
            revealed = try await current.store.renameFolder(ref, to: title).ref
        case let .reparent(ref, _):
            try await current.store.moveItems([ref], to: target, expecting: parents([ref]))
            revealed = ref
        case let .move(refs):
            try await current.store.moveItems(refs, to: target, expecting: parents(refs))
            revealed = refs.first
        }
        current.changed()
        guard session === current else { return }
        if let revealed {
            try await visit(revealed, reason: tr("World Tree"), as: .worldTree)
            atlasCommand = AtlasCommand(.locate(revealed))
        }
    }
}
