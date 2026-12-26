import LifeAgent
import LifeCore
import SwiftUI

struct ReviewControls: View {
    @Bindable var workspace: Workspace
    let session: OpenLibrary

    var body: some View {
        Picker(tr("Activity"), selection: $workspace.context.kind) {
            Text(tr("Runs")).tag(String?.none)
            Text(tr("Groups")).tag(Optional("task"))
            Text(tr("Reminders")).tag(Optional("taskDefinition"))
        }
        .labelsHidden().pickerStyle(.segmented)
        if !workspace.selection.isEmpty {
            Menu(tr("Use Collected Items")) {
                Button(tr("Review Evidence…")) { workspace.requestReview() }
                Button(tr("Review as a Group…")) { workspace.prompt = Prompt(.batch(workspace.selection)) }
                    .disabled(workspace.selection.count < 2)
                Button(tr("Set Review Reminder…")) { workspace.prompt = Prompt(.reminder(workspace.selection)) }
                    .disabled(session.reminder.active != nil)
            }.disabled(!workspace.canSwitch)
        }
        if let ticket = session.reminder.pending {
            Button(tr("Review Request…")) { workspace.prompt = Prompt(.scheduled(ticket)) }
                .disabled(!workspace.canSwitch)
        }
        if let active = session.reminder.active {
            Button {
                workspace.open(active.ref, reason: tr("Review reminder"))
            } label: {
                Label(tr("Active reminder"), systemImage: "bell.badge")
            }.buttonStyle(.link)
        }
        if let issue = session.reminder.issue { InlineIssue(text: issue) }
    }
}

struct ReminderSheet: View {
    let workspace: Workspace
    let inputs: [Reference]
    @State private var onEdit = false
    @State private var first = Date.now.addingTimeInterval(3600)
    @State private var hours = 24
    @State private var skip = false
    @State private var accepted = false

    var body: some View {
        ActionSheetBody(tr("Set Review Reminder…"), confirm: tr("Enable Reminder"), enabled: accepted) {
            guard let session = workspace.session else { throw WorkspaceError.missingLibrary }
            let trigger: ReviewTrigger = onEdit ? .editedSources :
                .interval(nextMS: Int64(first.timeIntervalSince1970 * 1000), periodMS: Int64(hours) * 3_600_000,
                          missed: skip ? .skip : .coalesce)
            let definition = try await session.reminder.create(inputs, trigger: trigger, in: session)
            try await workspace.visit(definition.ref, reason: tr("Review reminder"), as: .agents)
            workspace.context.kind = "taskDefinition"
        } content: {
            Text(tr("While this library is open, a reminder creates a request for source comparison. It never runs a model or sends data. Closing the library stops monitoring."))
                .font(.callout).foregroundStyle(.secondary)
            Picker(tr("When"), selection: $onEdit) {
                Text(tr("At an interval")).tag(false)
                Text(tr("After an edit")).tag(true).disabled(inputs.contains { $0.fragment != nil })
            }.pickerStyle(.segmented)
            if !onEdit {
                DatePicker(tr("First reminder"), selection: $first, in: Date.now...)
                Stepper(fmt("Every %lld hours", hours), value: $hours, in: 1...8760)
                Toggle(tr("Skip missed intervals instead of combining them"), isOn: $skip)
            } else {
                Text(tr("Only whole source items can be watched. Check the new text before approving."))
            }
            ScrollView {
                LazyVStack { ForEach(inputs, id: \.self) { ref in
                    ReferenceRow(workspace: workspace, ref: ref, reason: tr("Selection")).disabled(true)
                } }
            }.frame(height: 115)
            Toggle(tr("Watch only these sources. Require approval for every draft."), isOn: $accepted)
        }
    }
}

struct ReminderDetail: View {
    let workspace: Workspace
    let session: OpenLibrary
    let record: Record
    private var active: Bool { session.reminder.active?.id == record.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let data = (active ? session.reminder.active : record)?.content.payload,
               let trigger = try? JSONDecoder().decode(ReviewTrigger.self, from: data) {
                switch trigger {
                case .editedSources:
                    Label(tr("After an edit"), systemImage: "pencil")
                case let .interval(next, period, _):
                    LabeledContent(tr("Next reminder"), value: next.instant.formatted())
                    Text(fmt("Every %lld hours", period / 3_600_000))
                }
            }
            Text(tr("While this library is open, a reminder creates a request for source comparison. It never runs a model or sends data. Closing the library stops monitoring."))
                .font(.callout).foregroundStyle(.secondary)
            if active {
                Button(tr("Stop Monitoring")) {
                    workspace.run(tr("Updating request…")) { _ in try await session.reminder.stop(in: session) }
                }
                if let ticket = session.reminder.pending {
                    Button(tr("Review Request…")) { workspace.prompt = Prompt(.scheduled(ticket)) }
                }
            } else {
                Button(tr("Enable Reminder")) {
                    workspace.run(tr("Updating request…")) { _ in
                        try await session.reminder.resume(record, in: session)
                    }
                }.disabled(session.reminder.active != nil || session.reminder.busy)
            }
        }
    }
}

struct BatchDetail: View {
    let workspace: Workspace
    let session: OpenLibrary
    let record: Record
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledContent(tr("State"), value: RunState(rawValue: record.content.fields["state"] ?? "")?.title ?? tr("Unknown"))
            if let bytes = record.content.fields["maxBytes"] {
                LabeledContent(tr("Input byte limit"), value: bytes)
            }
            if let data = record.content.payload, let rows = try? JSONDecoder().decode([StepProgress].self, from: data) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    Divider()
                    LabeledContent(row.role, value: row.state.title)
                    Text(verbatim: row.model).font(.caption).foregroundStyle(.secondary)
                    ReferenceRow(workspace: workspace, ref: row.run, reason: tr("Agent Run"))
                }
                Button(tr("Open Review Group")) { workspace.prompt = Prompt(.batch([record.ref])) }
                    .disabled(!workspace.canSwitch)
            } else { InlineIssue(text: userMessage(LibraryError.corrupt)) }
        }
    }
}
