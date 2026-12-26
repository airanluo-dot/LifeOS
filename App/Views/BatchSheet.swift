import LifeAgent
import LifeCore
import SwiftUI

struct BatchSheet: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: Workspace
    let inputs: [Reference]

    @State private var model = BatchSession()
    @State private var read = false
    @State private var draft = false
    @State private var restored = false
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(tr("Group Review")).font(.title2.bold())
                Spacer()
                if let state = model.state { Text(state.title).foregroundStyle(.secondary) }
            }
            switch model.phase {
            case .loading, .preparing:
                if issue == nil {
                    ProgressView(tr("Preparing review…")).frame(maxWidth: .infinity, minHeight: 170)
                }
            case .editing:
                BatchEditor(model: model)
            case .awaiting:
                if let ticket = model.ticket { approval(ticket) }
            case .running, .stopping, .results:
                progress
            }
            if let issue { InlineIssue(text: issue) }
            Divider()
            footer
        }
        .padding(22)
        .frame(width: 620)
        .interactiveDismissDisabled(model.phase != .editing && model.phase != .results)
        .task {
            guard let session = workspace.session else { issue = userMessage(WorkspaceError.missingLibrary); return }
            do { try await model.load(inputs, in: session) }
            catch { issue = userMessage(error) }
        }
        .task(id: model.phase) {
            while model.phase == .running && !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                    try await model.refresh()
                } catch is CancellationError { return }
                catch { issue = userMessage(error); return }
            }
        }
        .onDisappear {
            let current = model
            Task { await current.close() }
        }
    }

    private func approval(_ ticket: BatchTicket) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(fmt("%lld at once · %lld bytes shared · Expires %@", ticket.parallelism, ticket.maxBytes,
                     ticket.expires.formatted(date: .omitted, time: .standard)))
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(ticket.steps, id: \.step.id) { row in
                        BatchRowHeader(row: row, rows: ticket.steps)
                        ForEach(Array(row.step.inputs.enumerated()), id: \.element) { index, ref in
                            if let item = model.items.first(where: { $0.id == ref }) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: "[\(index + 1)] \(item.label)")
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text(verbatim: item.excerpt.text)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                        Divider()
                    }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 240)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            Text(tr("Each task receives only its assigned text. Dependencies control order and never share results."))
                .font(.callout).foregroundStyle(.secondary)
            if model.isRecovered {
                Toggle(tr("I checked these restored items for later withdrawals and exclusions."), isOn: $restored)
                    .accessibilityIdentifier("batch.restored")
            }
            Toggle(tr("Allow each task to read the text shown for it"), isOn: $read)
                .accessibilityIdentifier("batch.read")
            Toggle(tr("Allow one local review and draft per task"), isOn: $draft)
                .accessibilityIdentifier("batch.write")
            Label(tr("Sending, original media and further exploration are denied."), systemImage: "lock")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !model.rows.isEmpty {
                let done = model.rows.filter { model.state(for: $0) == .completed }.count
                ProgressView(value: Double(done), total: Double(model.rows.count)) {
                    Text(fmt("%lld of %lld completed", done, model.rows.count))
                }
                if model.parent != nil {
                    Text(fmt("%lld bytes remain in the shared budget", model.remaining))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 13) {
                    ForEach(model.rows, id: \.step.id) { row in
                        BatchRowHeader(row: row, rows: model.rows)
                        HStack {
                            Text(model.state(for: row).title)
                            Spacer()
                            if model.phase == .results, let child = model.children[row.step.id] {
                                Button(tr("View Run")) { open(child.ref, as: .agents) }
                                if let report = model.artifact(for: row) {
                                    Button(tr("Open Report")) { open(report, as: .reports) }
                                        .accessibilityIdentifier("batch.result")
                                }
                            }
                        }
                        if let error = row.error {
                            InlineIssue(text: ReviewError(rawValue: error).map { userMessage($0) }
                                ?? tr("A required task did not finish."))
                        }
                        Divider()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 260)
            if model.canRetry {
                if model.retryBytes <= model.remaining {
                    Text(tr("Only unfinished tasks will be proposed again. A new approval is required."))
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    InlineIssue(text: tr("The remaining budget cannot cover a retry. Start a new group review."))
                }
            } else if model.canRecover {
                Text(tr("Check the interrupted tasks and pause unfinished work before resuming."))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var footer: some View {
        HStack {
            switch model.phase {
            case .loading, .editing, .preparing:
                Spacer()
                Button(tr("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                if model.phase == .editing {
                    Button(tr("Preview Request")) {
                        perform { try await model.prepare() }
                    }
                    .disabled(!model.canPrepare)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("batch.preview")
                }
            case .awaiting:
                Spacer()
                Button(tr("Decline")) {
                    perform { try await model.decline(); dismiss() }
                }.keyboardShortcut(.cancelAction)
                Button(tr("Start Group Review")) {
                    perform {
                        guard workspace.session === model.session else { throw WorkspaceError.changedLibrary }
                        try await model.approve(read: read, draft: draft, restored: restored)
                    }
                }
                .disabled(!read || !draft || (model.isRecovered && !restored))
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("batch.start")
            case .running:
                ProgressView().controlSize(.small)
                Text(tr("Comparing evidence…")).foregroundStyle(.secondary)
                Spacer()
                Button(tr("Pause")) { perform { try await model.stop(pause: true) } }
                Button(tr("Revoke and Stop")) { perform { try await model.stop(pause: false) } }
                    .keyboardShortcut(.cancelAction)
            case .stopping:
                ProgressView().controlSize(.small)
                Text(tr("Stopping tasks…")).foregroundStyle(.secondary)
                Spacer()
            case .results:
                if let parent = model.parent {
                    Button(tr("View Group Record")) { open(parent.ref, as: .library) }
                }
                Spacer()
                Button(tr("Done")) { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("batch.done")
                if model.canRecover {
                    Button(tr("Check and Pause")) { perform { try await model.recover() } }
                } else if model.canRetry && model.retryBytes <= model.remaining {
                    Button(tr("Preview Unfinished Tasks")) {
                        read = false
                        draft = false
                        restored = false
                        perform { try await model.retry() }
                    }.keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        issue = nil
        Task { @MainActor in
            do { try await operation() }
            catch is CancellationError { }
            catch { issue = userMessage(error) }
        }
    }

    private func open(_ ref: Reference, as section: Destination) {
        perform {
            guard workspace.session === model.session else { throw WorkspaceError.changedLibrary }
            try await workspace.visit(ref, reason: tr("Group Review"), as: section)
            dismiss()
        }
    }
}

private struct BatchEditor: View {
    @Bindable var model: BatchSession
    @State private var selected = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Stepper(fmt("%lld tasks", model.assignments.count), value: Binding(
                    get: { model.assignments.count },
                    set: { count in
                        selected = min(selected, count - 1)
                        model.resize(count)
                    }
                ), in: 2...4)
                Spacer()
                Picker(tr("At once"), selection: $model.parallelism) {
                    ForEach(1...max(model.assignments.count, 1), id: \.self) { count in
                        Text(String(count)).tag(count)
                    }
                }.fixedSize()
            }
            Picker(tr("Task"), selection: $selected) {
                ForEach(Array(model.assignments.enumerated()), id: \.element.id) { index, _ in
                    Text(fmt("Task %lld", index + 1)).tag(index)
                }
            }.labelsHidden().pickerStyle(.segmented)
            if model.assignments.indices.contains(selected) {
                let task = model.assignments[selected]
                BatchAssignmentEditor(assignment: Binding(
                    get: { model.assignments.first { $0.id == task.id } ?? task },
                    set: { next in
                        if let index = model.assignments.firstIndex(where: { $0.id == task.id }) {
                            model.assignments[index] = next
                        }
                    }
                ), items: model.items, first: selected == 0)
                Text(fmt("This task uses %lld bytes · Group limit %lld bytes",
                         model.bytes(for: model.assignments[selected]), model.ceiling))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Toggle(tr("Reserve enough input bytes for one retry"), isOn: $model.reserveRetry)
            if let problem = model.configurationIssue { InlineIssue(text: problem) }
            if model.omitted > 0 {
                Text(fmt("%lld items excluded because of access, missing text or size.", model.omitted))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

private struct BatchAssignmentEditor: View {
    @Binding var assignment: BatchAssignment
    let items: [BatchInput]
    let first: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField(tr("Task name"), text: $assignment.name)
                Picker(tr("Method"), selection: $assignment.method) {
                    ForEach(ReviewProvider.allCases) { method in
                        Text(method.title).tag(method)
                    }
                }.fixedSize()
            }
            if !first {
                Toggle(tr("Wait for the previous task to finish"), isOn: $assignment.waitForPrevious)
            }
            Text(tr("Choose the exact items this task may read.")).font(.callout)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(items) { item in
                        Toggle(isOn: Binding(
                            get: { assignment.included.contains(item.id) },
                            set: { on in
                                if on { assignment.included.insert(item.id) }
                                else { assignment.included.remove(item.id) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: item.label).lineLimit(1)
                                Text(verbatim: item.excerpt.text).lineLimit(2)
                                    .foregroundStyle(.secondary).font(.callout)
                            }
                        }
                    }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 182)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

private struct BatchRowHeader: View {
    let row: StepProgress
    let rows: [StepProgress]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: row.role).font(.headline)
            Text(fmt("%@ · %lld bytes", row.model, row.step.maxBytes))
                .font(.callout).foregroundStyle(.secondary)
            if !row.step.after.isEmpty {
                let names = rows.filter { row.step.after.contains($0.step.id) }.map(\.role)
                Text(fmt("After %@", names.joined(separator: ", ")))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}
