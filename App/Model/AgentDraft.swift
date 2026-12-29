import Foundation
import LifeAgent
import LifeCore

/// Plain editing state. A secret never belongs in this value, the Agent definition,
/// shared window state or the undo stack.
struct AgentDraft {
    enum Issue: Error, Equatable {
        case name, role, task, jsonKeys, endpoint, model, context, timeout, prices, connection, scope, tools, bytes, invalid
    }

    enum Field: String, Hashable {
        case context, output, timeout, inputPrice, outputPrice, bytes
    }

    var value: AgentDefinition
    private var editing = [Field: String]()
    private var alternatives = [ModelProvider: ModelProfile]()

    init(_ initial: AgentDefinition) { value = initial }

    var profile: ModelProfile { value.profile }
    var limited: Bool { value.allowed != nil }

    /// Preserve separate drafts while switching tabs. No destination inherits an old grant.
    mutating func choose(_ provider: ModelProvider) {
        guard provider != profile.provider else { return }
        alternatives[profile.provider] = profile
        value.profile = alternatives[provider] ?? ModelProfile(provider: provider)
        if provider == .source { chooseOutput(.evidence) }
        editing = editing.filter { $0.key == .bytes }
        clearConnection()
    }

    mutating func chooseOutput(_ format: AgentOutputFormat) {
        value.outputFormat = format == .evidence ? nil : format
        if format != .evidence { value.verbatimEvidence = nil }
        if format != .json { value.jsonKeys = nil }
    }

    var jsonKeyList: String {
        get { value.jsonKeys?.joined(separator: ",") ?? "" }
        set {
            let fields = newValue.replacingOccurrences(of: "，", with: ",")
                .components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            value.jsonKeys = fields == [""] ? nil : fields
        }
    }

    mutating func changeEndpoint(_ endpoint: String) {
        guard endpoint != profile.endpoint else { return }
        value.profile.endpoint = endpoint
        value.profile.model = ""
        clearPrices()
        clearConnection()
    }

    mutating func chooseModel(_ model: String) {
        guard model != profile.model else { return }
        value.profile.model = model
        clearPrices()
    }

    private mutating func clearConnection() {
        value.environment.allowLoopback = false
        value.environment.allowRemote = false
    }

    private mutating func clearPrices() {
        value.profile.qwenNoThink = nil
        value.profile.inputUSDPerMillion = nil
        value.profile.outputUSDPerMillion = nil
        editing[.inputPrice] = nil
        editing[.outputPrice] = nil
    }

    var connectionAllowed: Bool {
        get {
            guard profile.usesNetwork else { return false }
            return profile.isRemote ? value.environment.allowRemote : value.environment.allowLoopback
        }
        set {
            clearConnection()
            guard profile.usesNetwork, (try? profile.serviceURL(chat: true)) != nil else { return }
            if profile.isRemote { value.environment.allowRemote = newValue }
            else { value.environment.allowLoopback = newValue }
        }
    }

    func text(_ field: Field) -> String {
        if let text = editing[field] { return text }
        switch field {
        case .context: return String(profile.contextTokens)
        case .output: return String(profile.maxOutputTokens)
        case .timeout: return String(profile.timeoutSeconds)
        case .bytes: return String(value.environment.maxInputBytes)
        case .inputPrice, .outputPrice:
            let amount = field == .inputPrice ? profile.inputUSDPerMillion : profile.outputUSDPerMillion
            return amount.map { String($0).replacingOccurrences(of: ".", with: Locale.current.decimalSeparator ?? ".") } ?? ""
        }
    }

    /// Preserve partly typed numbers. They disable Save instead of silently committing stale values.
    mutating func set(_ text: String, for field: Field) {
        editing[field] = text
        let integer = text.utf8.allSatisfy({ (48...57).contains($0) }) ? Int(text) : nil
        switch field {
        case .bytes: value.environment.maxInputBytes = integer ?? 0
        case .context: value.profile.contextTokens = integer ?? 0
        case .output: value.profile.maxOutputTokens = integer ?? 0
        case .timeout: value.profile.timeoutSeconds = integer ?? 0
        case .inputPrice, .outputPrice:
            let plain = text.replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: ".")
            let price = plain.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) ? Double(plain) : nil
            let amount: Double? = text.isEmpty ? nil : (price ?? -1)
            if field == .inputPrice { value.profile.inputUSDPerMillion = amount }
            else { value.profile.outputUSDPerMillion = amount }
        }
    }

    /// nil uses only the separately approved run selection. An empty explicit scope denies every item.
    mutating func limitSelection(_ limit: Bool) {
        guard limit != limited else { return }
        value.allowed = limit ? value.memory : nil
    }

    mutating func add(_ ref: Reference, library: UUID, remember: Bool) throws {
        guard ref.library == library, ref.revision != nil, value.pins.contains(ref) || value.pins.count < 64,
              limited || remember else { throw Issue.scope }
        if limited, value.allowed?.contains(ref) != true { value.allowed?.append(ref) }
        if remember && !value.memory.contains(ref) { value.memory.append(ref) }
    }

    mutating func remove(_ ref: Reference) {
        value.allowed?.removeAll { $0 == ref }
        value.memory.removeAll { $0 == ref }
    }

    mutating func remember(_ ref: Reference, enabled: Bool) {
        guard value.pins.contains(ref) else { return }
        if enabled {
            if !value.memory.contains(ref) { value.memory.append(ref) }
        } else { value.memory.removeAll { $0 == ref } }
    }

    func issue(library: UUID, tools: [ToolDefinition]) -> Issue? {
        if value.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || value.name.utf8.count > 256 { return .name }
        if value.role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || value.role.utf8.count > 8_192 { return .role }
        if value.task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || value.task.utf8.count > 8_192 { return .task }
        if !value.hasValidOutputKeys { return .jsonKeys }
        if profile.usesNetwork {
            if (try? profile.serviceURL(chat: true)) == nil { return .endpoint }
            if profile.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || profile.model.utf8.count > 256 {
                return .model
            }
            if !connectionAllowed { return .connection }
        }
        guard (256...1_048_576).contains(profile.contextTokens), (1...65_536).contains(profile.maxOutputTokens),
              profile.maxOutputTokens < profile.contextTokens else { return .context }
        guard (1...600).contains(profile.timeoutSeconds) else { return .timeout }
        guard [profile.inputUSDPerMillion, profile.outputUSDPerMillion].compactMap({ $0 })
            .allSatisfy({ (0...1_000_000).contains($0) }) else { return .prices }
        if profile.usesNetwork, (profile.inputUSDPerMillion == nil) != (profile.outputUSDPerMillion == nil) {
            return .prices
        }
        guard (1...131_072).contains(value.environment.maxInputBytes) else { return .bytes }
        guard !value.environment.spaces.isEmpty else { return .scope }
        if value.enabled && !Set(value.tools).isSubset(of: Set(tools.filter(\.enabled).map(\.id))) { return .tools }
        do { try value.validate(library: library) }
        catch let error as ModelError where error.kind == .invalidProfile { return .model }
        catch { return .invalid }
        return nil
    }
}

struct AgentPinCandidate: Identifiable, Equatable, Sendable {
    let id: Reference
    let title: String
    let details: String
    let text: String
    let historical: Bool

    static func resolve(_ ref: Reference, library: Library, spaces: [Space]) async throws -> Self {
        guard ref.library == library.id, ref.revision != nil else { throw AgentDraft.Issue.scope }
        let record = try await library.read(ref)
        let latest = try await library.read(ref.latest)
        let projected = try await library.projected(ScopedSelection([ref], spaces: spaces))
        guard let text = projected.first?.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw AgentDraft.Issue.scope }
        let location = record.fragment(ref)?.location ?? Kind.name(record.kind)
        let details = [record.space.title, location, String(record.revision.uuidString.prefix(8))].joined(separator: " · ")
        return Self(id: ref, title: record.content.title, details: details, text: text,
                    historical: record.revision != latest.revision)
    }

    /// Search is an owner-side picker. Only individually projected, pinned hits can be added.
    /// A pasted latest link is always rejected, even when a head happens to exist.
    static func page(query: String, library: Library, spaces: [Space], offset: Int) async throws
        -> (rows: [Self], next: Int?) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.lowercased().hasPrefix("lifeos:") {
            guard let url = URL(string: query), let ref = try? Reference(url: url) else { throw AgentDraft.Issue.scope }
            let row = try await resolve(ref, library: library, spaces: spaces)
            return ([row], nil)
        }
        let batch = try await library.search(query, limit: 33, offset: offset)
        var rows = [Self]()
        for hit in batch.prefix(32) {
            try Task.checkCancellation()
            if let row = try? await resolve(hit.ref, library: library, spaces: spaces) { rows.append(row) }
        }
        return (rows, batch.count > 32 ? offset + 32 : nil)
    }
}
