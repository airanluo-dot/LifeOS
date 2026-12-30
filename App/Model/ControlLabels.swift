import Foundation
import LifeAgent

extension AgentOutputFormat {
    var controlTitle: String {
        switch self {
        case .evidence: tr("Cited evidence report")
        case .markdown: tr("Markdown document")
        case .json: tr("JSON object")
        }
    }
}

extension StepState {
    var controlTitle: String {
        switch self {
        case .queued: RunState.queued.title
        case .running: RunState.running.title
        case .awaitingApproval: RunState.awaitingApproval.title
        case .waitingExternal: RunState.waitingExternal.title
        case .reconciling: RunState.reconciling.title
        case .completed: RunState.completed.title
        case .failed: RunState.failed.title
        case .paused: RunState.paused.title
        case .cancelled: RunState.cancelled.title
        case .skipped: tr("Skipped")
        }
    }
}

extension CallState {
    var controlTitle: String {
        switch self {
        case .reserved: tr("Reserved")
        case .completed: tr("Completed")
        case .failed: tr("Failed")
        case .denied: tr("Declined")
        case .notSent: tr("Not sent")
        case .unknown: tr("Outcome unknown")
        case .confirmed: tr("Delivery confirmed")
        }
    }
}

func controlMessage(_ error: Error) -> String {
    if let failure = error as? ControlFailure { return controlExplanation(failure.rawValue) }
    if let model = error as? ModelError { return controlExplanation(model.code) }
    if let tool = error as? ToolboxError { return controlExplanation(tool.rawValue) }
    if error is DecodingError { return tr("This control document is incomplete or incompatible.") }
    return userMessage(error)
}

func controlExplanation(_ code: String) -> String {
    switch code {
    case "invalidDefinition", "invalidGraph", "invalidLoop", "invalidMapping":
        return tr("Check node settings, selected Agents, connections and loop limits.")
    case "invalidRun", "invalidExchange", "unsupportedVersion":
        return tr("This control document is incomplete or incompatible.")
    case "stalePreview", "changed":
        return tr("The reviewed version changed. Reopen the latest definition and check its dependencies.")
    case "invalidScope", "invalidInput", "missingEvidence":
        return tr("Check the input order, evidence, approved references and allowed spaces for each Agent.")
    case "approvalRequired": return tr("Review every required permission before starting.")
    case "declined": return tr("The request was declined. Start a new task to try again.")
    case "expired", "revoked": return tr("Permission expired or was revoked. Review the remaining work again.")
    case "timedOut", "timeout": return tr("The time limit was reached. Check the receipts before resuming.")
    case "versionConflict":
        return tr("The tool definition changed. Restore the original version or start a new run with the current tools.")
    case "toolDenied", "permissionDenied", "invalidArguments":
        return tr("Check tool availability, arguments and permissions for this Agent.")
    case "contextExceeded": return tr("The full request exceeds the model context. Reduce the selection or edit the model limits.")
    case "budgetExceeded", "quotaExceeded", "tooLarge":
        return tr("The next operation exceeds the remaining limits. No extra budget was granted.")
    case "reconciliationRequired", "outcomeUnknown":
        return tr("Delivery is uncertain. Check the service record before taking another action.")
    case "wrongReceipt": return tr("The proof does not match this pending operation.")
    case "deliveredWithoutOutput":
        return tr("The service processed this request without a usable result. Automatic replay is blocked.")
    case "notSent": return tr("The owner verified that the operation was not performed.")
    case "interrupted": return tr("The host was interrupted. Check saved steps and any pending deliveries.")
    case "rateLimited": return tr("The service is rate limiting requests. Wait until the displayed retry time.")
    case "offline": return tr("The service could not be reached. Reconnect, then review the remaining work.")
    case "rejected", "redirectDenied", "credentialUnavailable": return tr("Check the service URL, model and Keychain credential.")
    case "invalidResponse", "modelFailed": return tr("The response failed validation. No report was created for this step.")
    case "busy": return tr("An operation is already in progress. Wait for it to settle.")
    case "duplicate": return tr("This request identifier already belongs to another operation.")
    case "blocked": return tr("This task cannot be started from its current state.")
    case "unavailable", "capabilityUnavailable": return tr("A required source, tool or model is unavailable.")
    default: return tr("The operation could not be completed.") + " · " + code
    }
}

func controlDate(_ milliseconds: Int64) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1_000) }

extension ControlTrigger {
    var title: String {
        switch self {
        case .once: tr("Once")
        case .interval(_, let period, _): fmt("Every %lld seconds", period / 1_000)
        case .editedSources: tr("When the owner edits a source")
        case .networkRestored: tr("When connectivity returns")
        }
    }
}

func controlMoney(_ value: Double?) -> String {
    guard let value else { return tr("Unknown") }
    let minimum = 0.00000001
    let formatted = max(value, value > 0 ? minimum : 0)
        .formatted(.currency(code: "USD").precision(.fractionLength(2...8)))
    return value > 0 && value < minimum ? "< " + formatted : formatted
}
