import Foundation

public enum ModelProvider: String, Codable, CaseIterable, Sendable {
    case source, apple, lmStudio, compatible
}

/// A response capability is selected explicitly. A failed request never triggers a format or model fallback.
public enum ModelResponseFormat: String, Codable, CaseIterable, Sendable {
    case jsonSchema, jsonObject, prompt
}

/// Consumer-visible result, independent from the provider's wire format.
public enum AgentOutputFormat: String, Codable, CaseIterable, Sendable {
    case evidence, markdown, json
}

/// No credentials, Keychain identifiers, or file paths belong in a portable model configuration.
public struct ModelProfile: Codable, Equatable, Sendable {
    public var provider: ModelProvider
    public var endpoint: String
    public var model: String
    public var contextTokens: Int
    public var maxOutputTokens: Int
    public var temperature: Double
    public var timeoutSeconds: Int
    public var inputUSDPerMillion: Double?
    public var outputUSDPerMillion: Double?
    public var responseFormat: ModelResponseFormat
    /// An explicit, advisory Qwen3 template control. Absent in version 1 profiles by default.
    public var qwenNoThink: Bool?

    public init(provider: ModelProvider = .source, endpoint: String? = nil, model: String? = nil,
                contextTokens: Int = 8_192, maxOutputTokens: Int = 768, temperature: Double = 0,
                timeoutSeconds: Int = 120, inputUSDPerMillion: Double? = nil,
                outputUSDPerMillion: Double? = nil, responseFormat: ModelResponseFormat = .jsonSchema,
                qwenNoThink: Bool? = nil) {
        self.provider = provider
        self.endpoint = endpoint ?? (provider == .lmStudio ? "http://127.0.0.1:1234/v1" : "")
        self.model = model ?? (provider == .source ? "source" : provider == .apple ? "default" : "")
        self.contextTokens = contextTokens
        self.maxOutputTokens = maxOutputTokens
        self.temperature = temperature
        self.timeoutSeconds = timeoutSeconds
        self.inputUSDPerMillion = inputUSDPerMillion
        self.outputUSDPerMillion = outputUSDPerMillion
        self.responseFormat = responseFormat
        self.qwenNoThink = qwenNoThink
    }

    public var usesNetwork: Bool { provider == .lmStudio || provider == .compatible }
    public var isRemote: Bool {
        guard usesNetwork else { return false }
        return (try? ServiceRoot(endpoint, loopbackOnly: false).local) != true
    }

    public func validate() throws { try check(requireModel: true) }

    /// Display these exact, canonical URLs before approving discovery or changing a Keychain entry.
    public func serviceURL(chat: Bool) throws -> URL {
        guard usesNetwork else { throw ModelError(.invalidProfile) }
        return try ServiceRoot(endpoint, loopbackOnly: provider == .lmStudio).url(forChat: chat)
    }

    func check(requireModel: Bool) throws {
        guard (256...1_048_576).contains(contextTokens), (1...65_536).contains(maxOutputTokens),
              maxOutputTokens < contextTokens, (1...600).contains(timeoutSeconds),
              (0...2).contains(temperature),
              [inputUSDPerMillion, outputUSDPerMillion].compactMap({ $0 }).allSatisfy({ (0...1_000_000).contains($0) }),
              !requireModel || Self.isModelID(model)
        else { throw ModelError(.invalidProfile) }
        switch provider {
        case .apple, .source:
            guard qwenNoThink != true, endpoint.isEmpty, model == (provider == .apple ? "default" : "source"),
                  provider != .apple || responseFormat == .jsonSchema
            else { throw ModelError(.invalidProfile) }
        case .lmStudio, .compatible:
            _ = try ServiceRoot(endpoint, loopbackOnly: provider == .lmStudio)
        }
    }

    static func isModelID(_ value: String) -> Bool {
        (1...256).contains(value.utf8.count)
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
            && !value.unicodeScalars.contains(where: { $0.properties.isBidiControl })
    }

    func cost(input: Int, output: Int) -> Double? {
        guard usesNetwork else { return 0 }
        guard let i = inputUSDPerMillion, let o = outputUSDPerMillion else { return nil }
        return (Double(input) * i + Double(output) * o) / 1_000_000
    }
}

public struct ModelTool: Sendable, Equatable {
    public let name: String
    public let description: String
    public let inputSchema: Data

    public init(name: String, description: String, inputSchema: Data) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

/// A provider receives only projected input. Each tool round is another separately approved request.
/// Results have already been translated to source numbers by the host.
public struct ModelRequest: Sendable, Equatable {
    public let id: UUID
    public let role: String
    public let task: String
    public let inputs: [ReviewInput]
    public let tools: [ModelTool]
    public let toolResults: [String]
    public let format: AgentOutputFormat
    /// Declared top-level string fields for JSON mapping. Empty keeps the generic document wire format.
    public let jsonKeys: [String]

    public init(id: UUID = UUID(), role: String, task: String, inputs: [ReviewInput],
                tools: [ModelTool] = [], toolResults: [String] = [], format: AgentOutputFormat = .evidence,
                jsonKeys: [String] = []) {
        self.id = id
        self.role = role
        self.task = task
        self.inputs = inputs
        self.tools = tools
        self.toolResults = toolResults
        self.format = format
        self.jsonKeys = jsonKeys
    }
}

/// Neither editable nor decodable. Approval is tied to these exact bytes and operation ID.
/// Bearer credentials are appended to the HTTP header in the transport process only.
public struct PreparedModelRequest: Sendable, Equatable, Identifiable {
    public var id: UUID { request.id }
    public let profile: ModelProfile
    public let destination: URL?
    public let payload: Data
    public let maximumInputTokens: Int
    public var maximumTokens: Int { maximumInputTokens + profile.maxOutputTokens }
    public var maximumCostUSD: Double? {
        profile.cost(input: maximumInputTokens, output: profile.maxOutputTokens)
    }
    let request: ModelRequest
}

public struct ModelToolCall: Sendable, Equatable {
    public let name: String
    public let arguments: Data
    public init(name: String, arguments: Data) {
        self.name = name
        self.arguments = arguments
    }
}

public struct ModelUsage: Sendable, Equatable, Codable {
    public let inputTokens: Int
    public let outputTokens: Int
    public let estimated: Bool
    public let costUSD: Double?
    public let costEstimated: Bool

    public init(inputTokens: Int, outputTokens: Int, estimated: Bool, costUSD: Double?, costEstimated: Bool) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.estimated = estimated
        self.costUSD = costUSD
        self.costEstimated = costEstimated
    }
}

/// Validated findings, an untrusted document, or inert tool proposals. These are mutually exclusive.
public struct ModelReply: Sendable, Equatable {
    public let findings: [ModelFinding]
    public let toolCalls: [ModelToolCall]
    public let usage: ModelUsage
    public let receipt: Data
    public let document: String?

    public init(findings: [ModelFinding], toolCalls: [ModelToolCall] = [], usage: ModelUsage, receipt: Data,
                document: String? = nil) {
        self.findings = findings
        self.toolCalls = toolCalls
        self.usage = usage
        self.receipt = receipt
        self.document = document
    }
}

public typealias ModelAuthorization = @Sendable () async throws -> Void
public typealias ModelStream = @Sendable (String) -> Void
