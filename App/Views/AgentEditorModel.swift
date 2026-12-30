import LifeAgent
import SwiftUI

private struct AgentModelGatewayKey: EnvironmentKey {
    static let defaultValue = ModelGateway()
}

private struct ConnectionEpochKey: EnvironmentKey {
    static let defaultValue = UUID()
}

extension EnvironmentValues {
    var connectionEpoch: UUID {
        get { self[ConnectionEpochKey.self] }
        set { self[ConnectionEpochKey.self] = newValue }
    }

    var agentModelGateway: ModelGateway {
        get { self[AgentModelGatewayKey.self] }
        set { self[AgentModelGatewayKey.self] = newValue }
    }
}

extension ModelProvider {
    var agentTitle: String {
        switch self {
        case .source: tr("Compare source wording")
        case .apple: tr("Apple Foundation Models")
        case .lmStudio: "LM Studio"
        case .compatible: tr("OpenAI-compatible API")
        }
    }
}

extension ModelResponseFormat {
    var agentTitle: String {
        switch self {
        case .jsonSchema: "JSON Schema"
        case .jsonObject: tr("JSON object")
        case .prompt: tr("Prompt instructions")
        }
    }
}

struct AgentEditorModel: View {
    @Binding var draft: AgentDraft
    @Environment(\.agentModelGateway) private var gateway
    @Environment(\.connectionEpoch) private var connectionEpoch
    @State private var intent: ConnectionAction?
    @State private var credentialStatus: String?
    @State private var available: Bool?

    private var destination: URL? { try? draft.profile.serviceURL(chat: true) }

    var body: some View {
        Section {
            Picker(tr("Provider"), selection: Binding(
                get: { draft.profile.provider }, set: { draft.choose($0) }
            )) {
                ForEach(ModelProvider.allCases, id: \.self) { provider in
                    Text(verbatim: provider.agentTitle).tag(provider)
                        .accessibilityIdentifier("agent.provider.\(provider.rawValue)")
                }
            }
            .accessibilityIdentifier("agent.provider")

            switch draft.profile.provider {
            case .source:
                Label(tr("Uses local wording rules without a language model."), systemImage: "text.magnifyingglass")
                    .foregroundStyle(.secondary)
            case .apple:
                Button(tr("Check on-device availability")) {
                    Task {
                        let model = ModelProfile(provider: .apple)
                        available = (try? await gateway.discover(profile: model, authorize: {})) != nil
                    }
                }
                .accessibilityIdentifier("agent.checkApple")
                if let available {
                    Label(available ? tr("On-device model available")
                          : tr("Check Apple Intelligence settings and model downloads."),
                          systemImage: available ? "checkmark.circle" : "exclamationmark.triangle")
                }
                Text(tr("Runs on this Mac. No fallback to a network service."))
                    .font(.callout).foregroundStyle(.secondary)
            case .lmStudio, .compatible:
                settings
            }
        }
        .onChange(of: connectionEpoch) { _, _ in
            intent = nil
            credentialStatus = nil
        }
        .onChange(of: draft.profile.endpoint) { _, _ in credentialStatus = nil }
        .onChange(of: draft.profile.provider) { _, _ in credentialStatus = nil; available = nil }
        .sheet(item: $intent) { action in
            AgentConnectionSheet(action: action, profile: draft.profile, gateway: gateway) { chosen in
                draft.chooseModel(chosen)
            } updated: { message in
                credentialStatus = message
            }
        }
        if draft.profile.usesNetwork {
            connection
            credentials
        }
    }

    @ViewBuilder
    private var settings: some View {
        TextField(tr("Service URL"), text: Binding(
            get: { draft.profile.endpoint }, set: { draft.changeEndpoint($0) }
        ), prompt: Text(verbatim: draft.profile.provider == .lmStudio
                        ? "http://127.0.0.1:1234/v1" : "https://api.example.org/v1"))
        .autocorrectionDisabled()
        .accessibilityIdentifier("agent.endpoint")
        HStack {
            TextField(tr("Model ID"), text: Binding(
                get: { draft.profile.model }, set: { draft.chooseModel($0) }
            ))
            .autocorrectionDisabled()
            .accessibilityIdentifier("agent.model")
            Button(tr("Discover…")) { intent = .discover }
                .disabled(destination == nil)
                .accessibilityIdentifier("agent.discover")
        }
        Picker(tr("Structured output"), selection: $draft.value.profile.responseFormat) {
            ForEach(ModelResponseFormat.allCases, id: \.self) { format in
                Text(verbatim: format.agentTitle).tag(format)
            }
        }
        .accessibilityIdentifier("agent.format")
        Toggle(tr("Ask Qwen3 to skip reasoning (/no_think)"), isOn: Binding(
            get: { draft.value.profile.qwenNoThink == true },
            set: { draft.value.profile.qwenNoThink = $0 ? true : nil }
        ))
        .help(tr("Adds a Qwen3 instruction. The service may ignore it. Changing models clears this option."))
        .accessibilityIdentifier("agent.qwenNoThink")
        Text(tr("Choose a format the service supports. Switching models clears the price fields under Limits."))
            .font(.callout).foregroundStyle(.secondary)
    }

    private var connection: some View {
        Section {
            if let destination {
                Label(draft.profile.isRemote ? tr("Remote service") : tr("Loopback service"),
                      systemImage: draft.profile.isRemote ? "network" : "desktopcomputer")
                Text(verbatim: destination.absoluteString)
                    .font(.callout.monospaced()).textSelection(.enabled)
                    .accessibilityIdentifier("agent.destination")
                Toggle(draft.profile.isRemote ? tr("Allow requests to this remote service")
                       : tr("Allow requests to this loopback service"), isOn: $draft.connectionAllowed)
                .accessibilityIdentifier("agent.connection")
            } else {
                InlineIssue(text: draft.profile.provider == .lmStudio
                            ? tr("Use 127.0.0.1 or [::1] and include the API base path.")
                            : tr("Use HTTPS or a literal loopback address. Remove credentials, queries and fragments."))
            }
        } footer: {
            if draft.profile.isRemote {
                Text(tr("Each remote request needs confirmation. Review instructions, excerpts, tool data and destination before sending."))
            } else {
                Text(tr("Check the local server and port. A local service may forward data to other services."))
            }
        }
    }

    private var credentials: some View {
        Section {
            HStack {
                Button(tr("Check for Key…")) { intent = .check }
                    .accessibilityIdentifier("agent.checkKey")
                Button(tr("Set Key…")) { intent = .save }
                    .accessibilityIdentifier("agent.setKey")
                Button(tr("Remove Key…")) { intent = .remove }
                    .accessibilityIdentifier("agent.removeKey")
            }
            .disabled(destination == nil)
            if let credentialStatus {
                Label(credentialStatus, systemImage: "key").accessibilityIdentifier("agent.keyStatus")
            }
        } header: {
            Text(tr("Keychain"))
        } footer: {
            Text(tr("Only agents in this library copy using the same provider and URL share a key. Keys are excluded from exports."))
        }
    }
}

private enum ConnectionAction: String, Identifiable {
    case discover, check, save, remove
    var id: Self { self }

    var title: String {
        switch self {
        case .discover: tr("Discover Models")
        case .check: tr("Check Keychain")
        case .save: tr("Save or Replace Key")
        case .remove: tr("Remove Key")
        }
    }

    var details: String {
        switch self {
        case .discover: tr("Send a GET request to this address with its saved key, if any. No library content or instructions will be sent.")
        case .check: tr("Check this library copy for a key matching this provider and URL. Only the isolated service can read it.")
        case .save: tr("Save a Bearer token for this provider and URL in this library copy. The new key immediately replaces the existing one.")
        case .remove: tr("Remove this library copy’s key for this provider and URL. To revoke the token, also contact the provider.")
        }
    }
}

/// The verification sheet freezes the service and operation. A GET never runs on
/// opening an editor, switching providers, typing an address or checking a key.
private struct AgentConnectionSheet: View {
    let action: ConnectionAction
    let profile: ModelProfile
    let gateway: ModelGateway
    let chosen: @MainActor (String) -> Void
    let updated: @MainActor (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var secret = ""
    @State private var operation: Task<Void, Never>?
    @State private var problem: String?
    @State private var models: [String]?
    @State private var selection: String?
    @State private var filter = ""

    private var address: String {
        guard let url = try? profile.serviceURL(chat: false) else { return "" }
        return action == .discover ? url.absoluteString : String(url.absoluteString.dropLast("/models".count))
    }

    private var candidates: [String] {
        let items = models ?? []
        return filter.isEmpty ? items : items.filter { $0.localizedCaseInsensitiveContains(filter) }
    }

    private var secretValid: Bool {
        (1...4096).contains(secret.utf8.count) && secret.utf8.allSatisfy { (33...126).contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(action.title, systemImage: action == .discover ? "network" : "key")
                .font(.title2.weight(.semibold))
            Text(verbatim: address)
                .font(.callout.monospaced()).textSelection(.enabled)
                .accessibilityIdentifier("agent.connectionAddress")
            if models != nil {
                selectionList
            } else {
                Text(action.details).fixedSize(horizontal: false, vertical: true)
                if action == .save {
                    SecureField(tr("API key"), text: $secret)
                        .textFieldStyle(.roundedBorder)
                        .privacySensitive()
                        .accessibilityIdentifier("agent.apiKey")
                }
                if let problem { InlineIssue(text: problem) }
            }
            Divider()
            HStack {
                if operation != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button(tr("Cancel")) {
                    operation?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(operation != nil && action != .discover)
                .accessibilityIdentifier("agent.connectionCancel")
                if models != nil {
                    Button(tr("Use Model")) {
                        if let selection, candidates.contains(selection) {
                            chosen(selection)
                            dismiss()
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection.map { !candidates.contains($0) } ?? true)
                    .accessibilityIdentifier("agent.useModel")
                } else {
                    Button(action.title, role: action == .remove ? .destructive : nil) { perform() }
                        .disabled(operation != nil || address.isEmpty || (action == .save && !secretValid))
                        .accessibilityIdentifier("agent.connectionConfirm")
                }
            }
        }
        .padding(20)
        .frame(minWidth: 430, idealWidth: 510, maxWidth: 710)
        .interactiveDismissDisabled(operation != nil)
        .onDisappear { secret = ""; operation?.cancel() }
    }

    @ViewBuilder
    private var selectionList: some View {
        if models?.isEmpty == true {
            Text(tr("This service returned no models. Check that a model is loaded."))
        } else {
            TextField(tr("Filter models"), text: $filter)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("agent.modelFilter")
            List(candidates, id: \.self, selection: $selection) { model in
                Text(verbatim: model).font(.body.monospaced()).tag(model)
            }
            .frame(minHeight: 160, idealHeight: 230, maxHeight: 310)
            .accessibilityIdentifier("agent.models")
        }
    }

    private func perform() {
        guard operation == nil, !address.isEmpty else { return }
        problem = nil
        let gateway = self.gateway
        let approved = profile
        let preview = address
        let key = secret
        secret = ""
        operation = Task {
            defer { operation = nil }
            do {
                switch action {
                case .discover:
                    let values = try await gateway.discover(profile: approved) {
                        try Task.checkCancellation()
                        guard try approved.serviceURL(chat: false).absoluteString == preview
                        else { throw ModelError(.invalidEndpoint) }
                    }
                    try Task.checkCancellation()
                    models = values
                    return
                case .check:
                    let present = try await gateway.hasCredential(for: approved)
                    updated(present ? tr("Key saved for this service") : tr("No key saved for this service"))
                case .save:
                    try await gateway.setCredential(key, for: approved)
                    updated(tr("Key saved for this service"))
                case .remove:
                    try await gateway.setCredential(nil, for: approved)
                    updated(tr("Key removed from this Mac"))
                }
                dismiss()
            } catch {
                if !Task.isCancelled { problem = message(error) }
            }
        }
    }

    private func message(_ error: Error) -> String {
        guard let error = error as? ModelError else { return userMessage(error) }
        switch error.kind {
        case .credentialUnavailable: return tr("Keychain access failed. Check the key and allow access on this Mac.")
        case .invalidEndpoint: return tr("Check the provider and service URL.")
        case .invalidProfile: return tr("Check model settings and limits.")
        case .redirectDenied: return tr("The service redirected the request. Enter its final trusted URL.")
        case .offline: return tr("Connection failed. Check the service address, server and network.")
        case .rejected:
            if let status = error.httpStatus { return fmt("The service rejected the request (HTTP %lld).", status) }
            return tr("The service did not return a valid response.")
        case .rateLimited: return tr("The service is rate limiting requests. Try again later.")
        case .timedOut: return tr("The service did not respond before the timeout.")
        case .unavailable: return tr("Check network service isolation in Settings.")
        default: return tr("The service did not return a valid response.")
        }
    }
}
