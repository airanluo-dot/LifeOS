import Foundation
import Synchronization

/// The host owns approvals, budget reservations and reconciliation. This adapter performs
/// exactly one prepared operation. It cannot open a library, choose another model or run a tool.
public struct ModelGateway: Sendable {
    /// A local physical copy identifier supplied by the trusted app. Never derive
    /// it from a portable library UUID, a model profile or an imported manifest.
    private let credentialScope: UUID?

    public init(credentialScope: UUID? = nil) { self.credentialScope = credentialScope }

    /// Verify the embedded, authenticated service without a library, credential or HTTP request.
    public func verifyIsolation() async throws {
        let request = TransportRequest(.probe, service: "", timeout: 10, maxBytes: 64)
        let response = try await collect(request, authorize: {})
        guard response == Data("LifeOSNetwork-v1".utf8) else { throw ModelError(.invalidResponse) }
    }

    public func prepare(profile: ModelProfile, request: ModelRequest) throws -> PreparedModelRequest {
        try ProviderPrompt.prepare(profile, request)
    }

    public func perform(_ prepared: PreparedModelRequest, authorize: ModelAuthorization,
                        stream: @escaping ModelStream = { _ in }) async throws -> ModelReply {
        let profile = prepared.profile
        switch profile.provider {
        case .source: throw ModelError(.capabilityUnavailable)
        case .apple:
            try Task.checkCancellation()
            try await authorize()
            try Task.checkCancellation()
            return try await AppleAgentModel.perform(prepared, stream: stream)
        case .compatible, .lmStudio:
            let op = TransportRequest(.chat, service: profile.endpoint, loopbackOnly: profile.provider == .lmStudio,
                                      id: prepared.id, payload: prepared.payload, timeout: profile.timeoutSeconds,
                                      credentialScope: credentialScope)
            let parser = Mutex(ChatResponse(prepared))
            do {
                try await send(op, authorize: authorize) { bytes in
                    let delta = try parser.withLock { reply in
                        do { return try reply.feed(bytes) }
                        catch let issue as ModelError { throw reply.deliveryFailure(issue) }
                    }
                    if !delta.isEmpty && !Task.isCancelled { stream(delta) }
                }
            } catch let issue as ModelError {
                // A later transport failure must not erase a charge already
                // reported by a validated usage frame. Do not reclassify it.
                throw parser.withLock { $0.withReportedCost(issue) }
            }
            let (result, delta) = try parser.withLock { reply in
                do { return try reply.finish() }
                catch let issue as ModelError { throw reply.deliveryFailure(issue) }
            }
            guard !Task.isCancelled else {
                throw parser.withLock { $0.withReportedCost(ModelError(.outcomeUnknown)) }
            }
            if !delta.isEmpty { stream(delta) }
            return result
        }
    }

    /// Owner-initiated discovery returns model identifiers only. No selection is made.
    public func discover(profile: ModelProfile, authorize: ModelAuthorization) async throws -> [String] {
        try profile.check(requireModel: false)
        switch profile.provider {
        case .source: return ["source"]
        case .apple:
            guard AppleAgentModel.available else { throw ModelError(.unavailable) }
            return ["default"]
        case .lmStudio, .compatible:
            let op = TransportRequest(.models, service: profile.endpoint, loopbackOnly: profile.provider == .lmStudio,
                                      timeout: profile.timeoutSeconds, credentialScope: credentialScope)
            let data = try await collect(op, authorize: authorize)
            let result = try ProviderPrompt.checked(data, maxBytes: op.maxBytes, maxKeys: 16_384)
            guard let values = result["data"] as? [[String: Any]], values.count <= 4_096, result["error"] == nil
            else { throw ModelError(.invalidResponse) }
            var ids = Set<String>()
            for item in values {
                guard let id = item["id"] as? String, ModelProfile.isModelID(id) else {
                    throw ModelError(.invalidResponse)
                }
                ids.insert(id)
            }
            return ids.sorted()
        }
    }

    /// Bind a key to a physical copy, provider and service root. Passing nil removes only that key.
    public func setCredential(_ key: String?, for profile: ModelProfile) async throws {
        guard profile.usesNetwork else { throw ModelError(.invalidProfile) }
        try profile.check(requireModel: false)
        let operation = TransportRequest(key == nil ? .deleteCredential : .saveCredential, service: profile.endpoint,
                                         loopbackOnly: profile.provider == .lmStudio,
                                         payload: key.map { Data($0.utf8) } ?? Data(), credentialScope: credentialScope)
        try await send(operation, authorize: {}) { _ in throw ModelError(.invalidResponse) }
    }

    public func hasCredential(for profile: ModelProfile) async throws -> Bool {
        guard profile.usesNetwork, let credentialScope else { return false }
        try profile.check(requireModel: false)
        let operation = TransportRequest(.hasCredential, service: profile.endpoint,
                                         loopbackOnly: profile.provider == .lmStudio, maxBytes: 1,
                                         credentialScope: credentialScope)
        let response = try await collect(operation, authorize: {})
        guard response == Data([0]) || response == Data([1]) else { throw ModelError(.credentialUnavailable) }
        return response == Data([1])
    }

    /// Only public commits, trees and blobs under api.github.com. No bearer credential is sent.
    public func fetchGitHub(_ url: URL, maxBytes: Int, authorize: ModelAuthorization) async throws -> Data {
        try RepositoryURL.validate(url)
        return try await collect(TransportRequest(.repository, service: url.absoluteString, maxBytes: maxBytes),
                                 authorize: authorize)
    }

    private func collect(_ request: TransportRequest, authorize: ModelAuthorization) async throws -> Data {
        let result = Mutex(Data())
        try await send(request, authorize: authorize) { chunk in
            try result.withLock { bytes in
                guard chunk.count <= request.maxBytes - bytes.count else { throw ModelError(.tooLarge) }
                bytes.append(chunk)
            }
        }
        return result.withLock { $0 }
    }

    private func send(_ request: TransportRequest, authorize: ModelAuthorization,
                      consume: @escaping @Sendable (Data) throws -> Void) async throws {
        try request.check()
        try Task.checkCancellation()
        #if os(macOS)
        if Bundle.main.bundleURL.pathExtension == "app" || Bundle.main.bundleIdentifier == "dev.airanluo.LifeOS" {
            // Missing service, connection loss or peer mismatch is terminal. Never retry in-process.
            return try await IsolatedTransport.execute(request, authorize: authorize, consume: consume)
        }
        #endif
        try await authorize()
        try Task.checkCancellation()
        try await DirectTransport.execute(request, consume: consume)
    }
}
