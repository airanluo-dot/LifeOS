import LifeAgent

extension GitHubSource {
    var controlLocation: String {
        "\(owner)/\(repository) @ \(ref)" + (subdirectory.isEmpty ? "" : " · \(subdirectory)")
    }
}

extension KnowledgeState {
    var controlTitle: String {
        switch self {
        case .new: tr("New")
        case .changed: tr("Changed")
        case .unchanged: tr("Unchanged")
        case .duplicate: tr("Duplicate")
        case .missing: tr("Missing")
        case .conflict: tr("Conflict")
        }
    }

    var controlSymbol: String {
        switch self {
        case .new: "plus.circle"
        case .changed: "arrow.triangle.2.circlepath"
        case .unchanged: "equal.circle"
        case .duplicate: "doc.on.doc"
        case .missing: "questionmark.folder"
        case .conflict: "exclamationmark.triangle"
        }
    }
}

func controlKnowledgeMessage(_ error: Error) -> String {
    if let failure = error as? ModelError {
        switch failure.kind {
        case .rateLimited: return tr("GitHub’s request limit was reached. Try later or select a local checkout.")
        case .offline, .timedOut: return tr("GitHub is unavailable. Check the connection before trying again.")
        case .tooLarge: return tr("The response was too large. Select a smaller repository or a local folder.")
        case .cancelled: return tr("Cancelled")
        default: return tr("GitHub could not return this public revision. Check the repository and network service.")
        }
    }
    if error is ReviewError { return tr("The preview expired or was cancelled. Review the source again.") }
    guard let issue = error as? KnowledgeError else { return userMessage(error) }
    switch issue {
    case .invalidSource:
        return tr("Check the source name, repository and folder. Use relative subfolders and avoid aliases or links.")
    case .invalidDocument:
        return tr("The UTF-8 document, JSON structure or external document ID could not be validated.")
    case .limit: return tr("Select a smaller source or fewer documents.")
    case .unreadable: return tr("This folder could not be read. Choose a folder you can access.")
    case .stalePreview: return tr("The preview is out of date. Review the source again.")
    case .noSelection: return tr("Select one or more documents you can import.")
    case .conflict:
        return tr("The saved content, location or document ID conflicts with this source. Both copies are kept.")
    case .damagedBinding: return tr("The source record failed validation. Check this library before continuing.")
    case .invalidRepositoryResponse, .incompleteTree:
        return tr("GitHub returned incomplete or inconsistent data. Check the revision or use a local folder.")
    case .unavailable: return tr("The source is unavailable.")
    }
}
