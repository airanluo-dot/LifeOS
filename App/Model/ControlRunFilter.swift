import Foundation
import LifeAgent

/// Only the metadata of the runs loaded by this physical library is searchable.
/// Do not read the evidence behind a reference or index streamed model text.
struct ControlRunFilter: Equatable, Sendable {
    var text = ""
    var state: RunState?

    struct Match: Identifiable, Sendable {
        let id: UUID
        let name: String
        let state: RunState
        let recordedMS: Int64
        let matchedField: String?
    }

    func apply(to runs: [SavedRun]) throws -> [Match] {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ field: String) -> Bool { field.localizedStandardContains(term) }
        func hit(in run: WorkflowRun) -> String? {
            if term.isEmpty || matches(run.name) { return run.name }
            if matches(run.id.uuidString) { return run.id.uuidString }
            if let issue = run.error, matches(issue) { return issue }
            for step in run.steps {
                if matches(step.name) { return step.name }
                if let issue = step.error, matches(issue) { return issue }
            }
            for call in run.receipts {
                if matches(call.name) { return call.name }
                if matches(call.id.uuidString) { return call.id.uuidString }
                if let issue = call.error, matches(issue) { return issue }
            }
            return nil
        }
        return try runs.compactMap { saved in
            try Task.checkCancellation()
            let run = saved.value
            guard state == nil || run.state == state, let match = hit(in: run) else { return nil }
            return Match(id: saved.id, name: run.name, state: run.state, recordedMS: saved.recordedMS,
                         matchedField: run.name == match ? nil : match)
        }
    }
}
