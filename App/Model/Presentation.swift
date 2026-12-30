import Foundation
import LifeCore
import LifeAgent
import LifeExtensions

/// Keep user text out of localization keys. Only literals in the app call these functions.
func tr(_ key: String) -> String {
    Bundle.main.localizedString(forKey: key, value: key, table: "Localizable")
}

func fmt(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: tr(key), locale: Locale.current, arguments: arguments)
}

enum Destination: String, Codable, CaseIterable, Identifiable, Sendable {
    case overview, library, timeline, worldTree, superTimeline, projects, boards, connections
    case claims, bookmarks, selections, trails, control, agents, reviews, reports

    var id: String { rawValue }

    var isSpatial: Bool { self == .worldTree || self == .superTimeline }

    var kind: String? {
        switch self {
        case .overview, .library, .timeline, .connections, .worldTree, .superTimeline: nil
        case .projects: "project"
        case .boards: "canvas"
        case .claims: "claim"
        case .bookmarks: "bookmark"
        case .selections: "selection"
        case .trails: "trail"
        case .control: ControlKind.run
        case .agents: "run"
        case .reviews: "review"
        case .reports: "artifact"
        }
    }

    var title: String {
        switch self {
        case .overview: tr("Overview")
        case .library: tr("All Items")
        case .timeline: tr("Timeline")
        case .worldTree: tr("World Tree")
        case .superTimeline: tr("Super Timeline")
        case .projects: tr("Projects")
        case .boards: tr("Boards")
        case .connections: tr("Connections")
        case .claims: tr("Claims")
        case .bookmarks: tr("Bookmarks")
        case .selections: tr("Saved Selections")
        case .trails: tr("Trails")
        case .control: tr("Agent Control Center")
        case .agents: tr("Agent Center")
        case .reviews: tr("Reviews")
        case .reports: tr("Reports")
        }
    }

    var symbol: String {
        switch self {
        case .overview: "house"
        case .library: "tray.full"
        case .timeline: "calendar"
        case .worldTree: "tree"
        case .superTimeline: "timeline.selection"
        case .projects: "folder"
        case .boards: "rectangle.on.rectangle.angled"
        case .connections: "point.3.connected.trianglepath.dotted"
        case .claims: "quote.bubble"
        case .bookmarks: "bookmark"
        case .selections: "rectangle.stack"
        case .trails: "point.topleft.down.to.point.bottomright.curvepath"
        case .control: "point.3.connected.trianglepath.dotted"
        case .agents: "cpu"
        case .reviews: "checkmark.circle"
        case .reports: "doc.richtext"
        }
    }
}

extension Space {
    var title: String {
        switch self {
        case .personal: tr("Personal")
        case .study: tr("Study")
        case .work: tr("Work")
        case .restricted: tr("Private")
        }
    }
}

enum Kind {
    static let writable = ["note", "plan", "claim", "decision", "project", "event", "canvas"]
    static let filters = writable + [
        "folder",
        "audio", "video", "image", "pdf", "text", "file", "bookmark", "selection", "trail",
        "relation", "run", "review", "artifact",
        ControlKind.agent, ControlKind.workflow, ControlKind.run, ControlKind.schedule, ControlKind.result, ControlKind.imported
    ]

    static func name(_ raw: String) -> String {
        switch raw {
        case "audio": tr("Audio")
        case "video": tr("Video")
        case "image": tr("Image")
        case "pdf": "PDF"
        case "note": tr("Note")
        case "file": tr("File")
        case "folder": tr("Folder")
        case "text": tr("Text")
        case "event": tr("Event")
        case "plan": tr("Plan")
        case "claim": tr("Claim")
        case "decision": tr("Decision")
        case "project": tr("Project")
        case "canvas": tr("Board")
        case "bookmark": tr("Bookmark")
        case "selection": tr("Selection")
        case "trail": tr("Trail")
        case "relation": tr("Relation")
        case "task": tr("Review group")
        case "taskDefinition": tr("Review reminder")
        case "run": tr("Agent Run")
        case "review": tr("Review")
        case "artifact": tr("Report")
        case ControlKind.agent: tr("Agent")
        case ControlKind.workflow: tr("Workflow")
        case ControlKind.run: tr("Workflow Run")
        case ControlKind.schedule: tr("Schedule")
        case ControlKind.result: tr("Step Output")
        case ControlKind.imported: tr("Control Archive")
        default: raw
        }
    }

    static func symbol(_ raw: String) -> String {
        switch raw {
        case "audio": "waveform"
        case "video": "film"
        case "image": "photo"
        case "pdf": "doc.richtext"
        case "text": "doc.text"
        case "note": "note.text"
        case "event": "calendar"
        case "folder": "folder.fill"
        case "plan": "checklist"
        case "claim": Destination.claims.symbol
        case "decision": "checkmark.seal"
        case "project": Destination.projects.symbol
        case "canvas": Destination.boards.symbol
        case "bookmark": Destination.bookmarks.symbol
        case "selection": Destination.selections.symbol
        case "trail": Destination.trails.symbol
        case "relation": "arrow.right"
        case "task": "person.2"
        case "taskDefinition": "bell"
        case "run": Destination.agents.symbol
        case "review": Destination.reviews.symbol
        case "artifact": Destination.reports.symbol
        case ControlKind.agent: "person.crop.square"
        case ControlKind.workflow: Destination.control.symbol
        case ControlKind.run: "list.bullet.indent"
        case ControlKind.schedule: "calendar.badge.clock"
        case ControlKind.result: "doc.text"
        case ControlKind.imported: "archivebox"
        default: "doc"
        }
    }

    static func predicate(_ type: String) -> String {
        switch type {
        case "cites": tr("Cites")
        case "supports": tr("Supports")
        case "contradicts": tr("Contradicts")
        case "context": tr("Gives context for")
        case "dependsOn": tr("Depends on")
        case "updates", "supersedes": tr("Updates")
        case "mentions": tr("Mentions")
        default: type
        }
    }
}

extension Int64 {
    var instant: Date { Date(timeIntervalSince1970: Double(self) / 1_000) }
}

func timestamp(_ ms: Int) -> String {
    let seconds = ms / 1_000
    let time = seconds >= 3_600
        ? String(format: "%d:%02d:%02d", seconds / 3_600, seconds / 60 % 60, seconds % 60)
        : String(format: "%d:%02d", seconds / 60, seconds % 60)
    return ms % 1_000 == 0 ? time : time + String(format: ".%03d", ms % 1_000)
}

extension Fragment {
    var location: String {
        switch anchor {
        case let .media(start, end, _): "\(timestamp(start)) – \(timestamp(end))"
        case let .pdf(page, _, _, _, _, _): fmt("Page %lld", page)
        case let .text(_, start, length, _, _): fmt("Text %lld–%lld", start + 1, start + length)
        case let .web(url, _, _): url
        case let .record(_, key, field): "\(key) · \(field)"
        case .node: tr("Board item")
        }
    }
}

extension Record {
    func fragment(_ ref: Reference) -> Fragment? {
        guard let fragment = ref.fragment, ref.revision == revision, ref.object == id else { return nil }
        return content.fragments.first { $0.id == fragment }
    }

    var agentExcluded: Bool {
        space == .restricted || content.deleted ||
        ["excluded", "quarantined", "lockedOut"].contains(content.fields["memory"])
    }

    var originalName: String {
        // A name from an archive is a label, never a path to read or write.
        let candidate = content.fields["filename"] ?? content.title
        let safe = (candidate as NSString).lastPathComponent
            .components(separatedBy: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:\\")))
            .joined(separator: "-")
        return safe.isEmpty || safe.hasPrefix(".") ? "LifeOS-\(id.uuidString)" : safe
    }
}

enum WorkspaceError: Error {
    case missingLibrary, changedLibrary, ambiguousLibrary, invalidFile, oversized, empty, stale, disallowed
}

func userMessage(_ error: Error) -> String {
    if let issue = error as? LibraryError {
        switch issue {
        case .wrongLibrary: return tr("This link belongs to a different library. Open its library and try again.")
        case .unavailable: return tr("This item is unavailable or access is restricted.")
        case .offline: return tr("The original is offline. The saved reference is unchanged.")
        case .deleted: return tr("This item is in the trash.")
        case .invalidReference, .invalidAnchor, .invalidLink, .invalidRange:
            return tr("The exact location could not be verified. No substitute was opened.")
        case .corrupt, .malformed: return tr("The data failed validation. Check the source and try again.")
        case .unsupportedVersion, .unsupportedSchema: return tr("This format requires a different version of LifeOS.")
        case .repeatedRequest, .staleCursor, .conflict:
            return tr("A newer change exists. Compare versions before saving again.")
        case .destinationExists: return tr("Choose a new name. Existing data will be kept.")
        case .tooLarge: return tr("The data exceeds the current size limit.")
        case .ambiguous: return tr("More than one location matches. Open the original to confirm.")
        case .locked: return tr("The library is locked. Try again after the other operation finishes.")
        case .cancelled: return tr("Cancelled")
        case .invalidCommand: return tr("This action is not valid for the selected item.")
        @unknown default: break
        }
    }
    if let issue = error as? WorkspaceError {
        switch issue {
        case .missingLibrary: return tr("The library could not be found. Choose its folder again.")
        case .changedLibrary: return tr("The selected folder no longer contains the same library.")
        case .ambiguousLibrary: return tr("Several copies of this library are open. Choose a copy before following this link.")
        case .invalidFile: return tr("Choose a regular file or a LifeOS library folder.")
        case .oversized: return tr("This batch is too large. Import fewer or smaller files.")
        case .empty: return tr("Add at least one item first.")
        case .stale: return tr("Your window has changed. Try again with the current selection.")
        case .disallowed: return tr("This selection includes private or excluded material. Remove it before review.")
        }
    }
    if let issue = error as? BackupError {
        switch issue {
        case .passwordLength: return tr("Use a password of 12 to 4096 UTF-8 bytes.")
        case .invalidOrUnauthenticated: return tr("The password is incorrect or the backup is damaged.")
        case .unsupportedFormat: return tr("This backup format is not supported.")
        case .invalidTarget: return tr("Choose a new backup destination.")
        }
    }
    if let issue = error as? ModuleError {
        switch issue {
        case .quota: return tr("The extension data exceeds its limit.")
        case .denied: return tr("This capability has not been approved.")
        case .unavailable: return tr("This extension is unavailable. The original is still accessible.")
        case .incompatibleAPI, .versionConflict: return tr("This extension version is incompatible or already installed.")
        case .stalePreview, .staleCatalog, .invalidCursor: return tr("Extension settings changed. Refresh and try again.")
        default: return tr("The extension or document failed validation.")
        }
    }
    return error.localizedDescription
}

struct Notice: Identifiable {
    let id = UUID()
    let title: String
    let detail: String

    init(_ error: Error) {
        title = tr("Unable to complete the action")
        detail = userMessage(error)
    }

    init(_ title: String, _ detail: String) {
        self.title = title
        self.detail = detail
    }
}
