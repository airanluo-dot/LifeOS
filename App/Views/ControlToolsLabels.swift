import LifeAgent

extension ToolCapability {
    var controlTitle: String {
        switch self {
        case .locateSelection: tr("Locate approved sources and excerpts")
        case .readSelection: tr("Read explicitly approved text")
        case .searchSelection: tr("Search within approved text")
        case .traverseSelection: tr("Follow approved relations between approved items")
        case .inspectEvidence: tr("Inspect evidence in the approved selection")
        }
    }
}

extension ToolDefinition {
    var controlTitle: String {
        guard isBuiltin else { return name }
        switch operationName {
        case "read": return tr("Read Excerpt")
        case "locate": return tr("Locate Source")
        case "search": return tr("Search Selection")
        case "neighbors": return tr("Inspect Relations")
        case "explore": return tr("Explore Paths")
        case "evidence": return tr("Check Evidence")
        default: return name
        }
    }

    var controlSummary: String {
        switch operationName {
        case "read": tr("Return only the approved text, with no surrounding paragraphs.")
        case "locate": tr("Verify the exact version and position of a source.")
        case "search": tr("Find matching text within the selection. Previews require read access.")
        case "neighbors": tr("List approved neighboring items and the direction of each relation.")
        case "explore": tr("Explore paths between selected items within a depth limit.")
        case "evidence": tr("Trace sources, counterevidence and gaps for review.")
        case "matchingLines": tr("Extract lines containing the search text.")
        case "headings": tr("Extract lines that start with Markdown heading marks.")
        case "countOccurrences": tr("Count non-overlapping occurrences of the search text.")
        default: description
        }
    }
}

extension ToolRuntimeStatus {
    var controlState: String {
        if !definition.enabled { return tr("Disabled") }
        if activeRequests > 0 { return tr("Running") }
        return openSessions > 0 ? tr("In use") : tr("Ready")
    }

    var controlSymbol: String {
        if !definition.enabled { return "pause.circle" }
        if activeRequests > 0 { return "waveform" }
        return openSessions > 0 ? "link" : "checkmark.circle"
    }
}

extension ControlToolChange {
    var controlTitle: String {
        switch action {
        case .install: current == nil ? tr("Install Tool") : tr("Upgrade Tool")
        case .enable: tr("Enable")
        case .disable: tr("Disable")
        case .uninstall: tr("Uninstall")
        case .rollback: tr("Restore Tool Version")
        }
    }
}

func controlToolMessage(_ error: Error) -> String {
    if error is ControlFailure { return tr("The data failed validation. Check the source and try again.") }
    guard let error = error as? ToolboxError else { return userMessage(error) }
    switch error {
    case .incompatibleAPI: return tr("Choose a tool manifest for schema 1 and API 1.")
    case .malformedManifest: return tr("Check the tool name, operation, limits and capability in the JSON manifest.")
    case .versionConflict: return tr("Choose a new tool version or restore a previous version from this library.")
    case .permissionDenied: return tr("This capability has not been approved.")
    case .changed, .revoked: return tr("Tool settings changed. Review the current version before trying again.")
    case .damagedCatalog: return tr("The tool catalog failed validation. Check this library before continuing.")
    case .quotaExceeded: return tr("The tool catalog has reached its limit.")
    case .timeout: return tr("The tool request timed out.")
    case .invalidArguments, .invalidResponse, .unavailable: return tr("This tool is unavailable.")
    }
}
