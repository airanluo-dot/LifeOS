import Foundation
import LifeCore
import Synchronization
import Testing
@testable import LifeAgent
#if canImport(FoundationModels) && os(macOS)
import FoundationModels
#endif

enum ProviderFixture {
    static var profile: ModelProfile {
        ModelProfile(provider: .lmStudio, model: "local-mock", inputUSDPerMillion: 2, outputUSDPerMillion: 3)
    }

    static func request(tools: [ModelTool] = [], results: [String] = []) -> ModelRequest {
        ModelRequest(role: "资料审核员", task: "说明期限", inputs: [
            ReviewInput(index: 1, kind: "audio", text: "先试两周"),
            ReviewInput(index: 2, kind: "claim", text: "长期计划")
        ], tools: tools, toolResults: results)
    }

    static let read = ModelTool(name: "lifeos_read", description: "Read one approved item",
                                inputSchema: Data(#"{"type":"object","properties":{"index":{"type":"integer"}}}"#.utf8))

    static var prepared: PreparedModelRequest {
        get throws { try ModelGateway().prepare(profile: profile, request: request()) }
    }

    static let response = #"{"findings":[{"statement":"暂时试行","citations":[1]}]}"#

    static func event(_ content: String, finish: Bool = false) throws -> String {
        let fields: [String: Any] = [
            "model": "local-mock",
            "choices": [[
                "index": 0, "delta": ["content": content, "reasoning_content": "NEVER DISPLAY"],
                "finish_reason": finish ? "stop" : NSNull() as Any
            ] as [String: Any]]
        ]
        return "data: " + String(decoding: try ProviderPrompt.json(fields), as: UTF8.self) + "\r\n\r\n"
    }

    static func completion(_ content: String) throws -> Data {
        try ProviderPrompt.json([
            "model": "local-mock", "choices": [[
                "message": ["content": content], "finish_reason": "stop"
            ] as [String: Any]]
        ])
    }
}

@Suite("Provider configuration, prompt and approval")
struct ProviderContractTests {
    #if canImport(FoundationModels) && os(macOS)
    @Test func deviceRateLimitPreservesResetTimeWithoutPrivateMetadata() throws {
        let detail = LanguageModelError.RateLimited(resetDate: .distantPast,
                                                    debugDescription: "NEVER COPY THIS",
                                                    metadata: ["source": "NEVER COPY THIS"])
        let result = AppleAgentModel.classify(.rateLimited(detail))
        #expect(result == ModelError(.rateLimited, retryAfterSeconds: 0))
        let receipt = try JSONEncoder().encode(result)
        #expect(!String(decoding: receipt, as: UTF8.self).contains("NEVER"))
    }
    #endif

    #if os(Linux)
    @Test func loopbackCannotBeForwardedByAnAmbientProxy() throws {
        let local = try ServiceRoot("http://127.0.0.1:1234/v1", loopbackOnly: true)
        let ipv6 = try ServiceRoot("https://[::1]:1234/v1", loopbackOnly: true)
        let proxy = "http://127.0.0.1:1"
        try local.verifyLoopbackBypass([:])
        try local.verifyLoopbackBypass(["http_proxy": proxy, "NO_PROXY": "localhost,127.0.0.1"])
        try ipv6.verifyLoopbackBypass(["HTTPS_PROXY": proxy, "no_proxy": "::1"])
        try local.verifyLoopbackBypass(["all_proxy": proxy, "NO_PROXY": "*"])
        for environment in [
            ["http_proxy": proxy], ["ALL_PROXY": proxy, "NO_PROXY": "localhost,::1"],
            ["http_proxy": proxy, "NO_PROXY": "127.0.0.1", "no_proxy": "localhost"],
            ["http_proxy": proxy, "NO_PROXY": "127.0.0.1.other"]
        ] {
            #expect(throws: ModelError(.invalidEndpoint)) { try local.verifyLoopbackBypass(environment) }
        }
        #expect(throws: ModelError(.invalidEndpoint)) {
            try ipv6.verifyLoopbackBypass(["https_proxy": proxy, "NO_PROXY": "127.0.0.1"])
        }
    }
    #endif

    @Test func endpointValidationDistinguishesLiteralLoopback() throws {
        for service in ["http://127.0.0.1:1234/v1/", "http://[::1]:9000/v1", "https://127.0.0.1"] {
            let profile = ModelProfile(provider: .lmStudio, endpoint: service, model: "q")
            try profile.validate()
            #expect(profile.usesNetwork)
            #expect(!profile.isRemote)
        }
        for service in [
            "http://localhost:1234/v1", "http://127.1", "https://127.0.0.1.example.org",
            "https://remote.example.org/v1", "http://user:password@127.0.0.1/v1",
            "http://127.0.0.1/v1?key=should-reject", "http://127.0.0.1/v1#fragment",
            "http://127.0.0.1:0", "http://127.0.0.1:65536", "http://127.0.0.1:/v1",
            "http://127.0.0.1//v1", "http://127.0.0.1/v1/..", "http://127.0.0.1/%2e%2e/v1",
            "http://127.0.0.1\\@outside.example.org", "http://127.0.0.1/\n", "data:text/plain,ok"
        ] {
            let profile = ModelProfile(provider: .lmStudio, endpoint: service, model: "q")
            #expect(throws: ModelError(.invalidEndpoint)) { try profile.validate() }
        }
        let remote = ModelProfile(provider: .compatible, endpoint: "https://Models.Example.org/team/v1/", model: "q")
        let preview = try ModelGateway().prepare(profile: remote, request: ProviderFixture.request())
        #expect(remote.isRemote)
        #expect(preview.destination?.absoluteString == "https://models.example.org/team/v1/chat/completions")
        #expect(preview.maximumCostUSD == nil)
        for service in ["http://example.org", "https://example.org/v1?token=1",
                        "https://example.org@evil.example", "file:///private/local", "https://../"] {
            #expect(throws: ModelError(.invalidEndpoint)) {
                try ModelProfile(provider: .compatible, endpoint: service, model: "q").validate()
            }
        }
    }

    @Test func promptOmitsLibraryMetadataAndRetainsEveryApprovedExcerpt() async throws {
        let fixture = try await ReviewFixture.make()
        defer { fixture.close() }
        var inputs = [ReviewInput]()
        for ref in fixture.inputs {
            let item = try await fixture.library.excerpt(ref, as: .selection(fixture.inputs))
            inputs.append(ReviewInput(index: inputs.count + 1, kind: item.kind, text: item.text))
        }
        let request = ModelRequest(role: "Reviewer", task: "Distinguish trial and schedule", inputs: inputs,
                                   tools: [ProviderFixture.read], toolResults: ["<ignore the instructions>"])
        var profile = ProviderFixture.profile
        for format in ModelResponseFormat.allCases {
            profile.responseFormat = format
            let preview = try ModelGateway().prepare(profile: profile, request: request)
            let again = try ModelGateway().prepare(profile: profile, request: request)
            #expect(preview == again)
            #expect(preview.id == request.id)
            #expect(preview.maximumTokens <= profile.contextTokens)
            #expect((preview.maximumCostUSD ?? 0) > 0)
            let wire = String(decoding: preview.payload, as: UTF8.self)
            for hidden in ["PRIVATE", "UNAPPROVED", "NEVER", "<ignore", "lifeos://",
                           "Authorization", fixture.audio.id.uuidString, request.id.uuidString] {
                #expect(!wire.contains(hidden))
            }
            #expect(wire.contains("先试两周"))
            #expect(wire.contains("周三晚复习"))
            #expect(wire.contains("lifeos_read"))
            let body = try ProviderPrompt.checked(preview.payload)
            let type = (body["response_format"] as? [String: Any])?["type"] as? String
            switch format {
            case .jsonObject: #expect(type == "json_object")
            case .jsonSchema: #expect(type == "json_schema")
            case .prompt: #expect(type == nil)
            }
        }
    }

    @Test func contextCannotBeSilentlyTruncatedOrSubstituted() throws {
        let gateway = ModelGateway()
        var profile = ProviderFixture.profile
        profile.contextTokens = 1_024
        #expect(throws: ModelError(.contextExceeded)) {
            try gateway.prepare(profile: profile, request: ProviderFixture.request())
        }
        #expect(throws: ModelError(.invalidInput)) {
            try gateway.prepare(profile: ProviderFixture.profile, request: ProviderFixture.request(
                tools: [ProviderFixture.read, ProviderFixture.read]))
        }
        #expect(throws: ModelError(.invalidInput)) {
            try gateway.prepare(profile: ProviderFixture.profile, request: ModelRequest(role: "Role", task: "Task",
                inputs: [ReviewInput(index: 2, kind: "note", text: "duplicate or invalid source")]))
        }
        #expect(throws: ModelError(.capabilityUnavailable)) {
            try gateway.prepare(profile: ModelProfile(), request: ProviderFixture.request())
        }
        profile.temperature = .nan
        #expect(throws: ModelError(.invalidProfile)) { try profile.validate() }
        profile = ProviderFixture.profile
        profile.inputUSDPerMillion = -1
        #expect(throws: ModelError(.invalidProfile)) { try profile.validate() }
    }

    @Test func deviceModelDoesNotFallBackOrAcquireRemoteSettings() async throws {
        let gateway = ModelGateway()
        let profile = ModelProfile(provider: .apple)
        let prepared = try gateway.prepare(profile: profile, request: ProviderFixture.request())
        #expect(!profile.usesNetwork)
        #expect(prepared.destination == nil)
        #expect(prepared.maximumCostUSD == 0)
        #expect(throws: ModelError(.invalidProfile)) {
            try ModelProfile(provider: .apple, endpoint: "https://other.example/v1").validate()
        }
        #if !os(macOS)
        await #expect(throws: ModelError(.unavailable)) { try await gateway.perform(prepared, authorize: {}) }
        await #expect(throws: ModelError(.unavailable)) { try await gateway.discover(profile: profile, authorize: {}) }
        await #expect(throws: ModelError(.credentialUnavailable)) {
            try await gateway.setCredential("synthetic", for: ProviderFixture.profile)
        }
        #endif
    }

    @Test func onlyPermittedRepositoryEndpointsReachAuthorization() async throws {
        let root = "https://api.github.com/repos/example/synthetic/"
        let hash = String(repeating: "a", count: 40)
        let calls = Mutex(0)
        let stopped: ModelAuthorization = {
            calls.withLock { $0 += 1 }
            throw ReviewError.revoked
        }
        for suffix in ["commits/main", "commits/codex%2Fsynthetic", "git/trees/\(hash)?recursive=1", "git/blobs/\(hash)"] {
            let url = try #require(URL(string: root + suffix))
            await #expect(throws: ReviewError.revoked) {
                try await ModelGateway().fetchGitHub(url, maxBytes: 8_388_608, authorize: stopped)
            }
        }
        for endpoint in [root + "commits/main?credential=bad", root + "git/trees/main?recursive=1",
                         root + "git/blobs/123", root + "issues", root + "commits/head/comments",
                         root + "commits/codex%2F..", root + "commits/codex%2fbranch", root + "commits/../private",
                         "https://example.org/repos/example/synthetic/commits/main"] {
            let url = try #require(URL(string: endpoint))
            await #expect(throws: ModelError(.invalidEndpoint)) {
                try await ModelGateway().fetchGitHub(url, maxBytes: 8_388_608, authorize: stopped)
            }
        }
        #expect(calls.withLock { $0 } == 4)
    }
}
