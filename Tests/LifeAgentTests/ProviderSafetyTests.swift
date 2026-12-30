import Foundation
import Synchronization
import Testing
@testable import LifeAgent

@Suite("Provider credential, cancellation and delivery boundaries")
struct ProviderSafetyTests {
    @Test func keysBelongToOnePhysicalLibraryProviderAndCanonicalRoot() async throws {
        let one = UUID(), two = UUID()
        let endpoint = "http://127.0.0.1:1234/v1"
        func binding(_ id: UUID?, _ service: String, loopback: Bool = true) throws -> Data? {
            let op = TransportRequest(.models, service: service, loopbackOnly: loopback, credentialScope: id)
            return ModelCredentials.binding(op, root: try ServiceRoot(service, loopbackOnly: loopback))
        }
        let expected = try #require(try binding(one, endpoint))
        #expect(try binding(one, endpoint + "/") == expected)
        #expect(try binding(one, endpoint + "/other") != expected)
        #expect(try binding(one, endpoint, loopback: false) != expected)
        #expect(try binding(two, endpoint) != expected)
        #expect(try binding(nil, endpoint) == nil)
        let profile = ProviderFixture.profile, request = ProviderFixture.request()
        let preview = try ModelGateway(credentialScope: one).prepare(profile: profile, request: request)
        let copy = try ModelGateway(credentialScope: two).prepare(profile: profile, request: request)
        #expect(preview == copy)
        #expect(!String(decoding: preview.payload, as: UTF8.self).contains(one.uuidString))
        #expect(try await ModelGateway().hasCredential(for: profile) == false)
        await #expect(throws: ModelError(.credentialUnavailable)) {
            try await ModelGateway().setCredential("synthetic", for: profile)
        }
        #expect(throws: ModelError(.invalidInput)) {
            try TransportRequest(.probe, service: "", credentialScope: one).check()
        }
        #expect(throws: ModelError(.invalidEndpoint)) {
            try TransportRequest(.repository, service: "https://api.github.com/repos/a/b/commits/main",
                                 credentialScope: one).check()
        }
        // SwiftPM and the CLI never have the XPC service's Keychain implementation.
        #expect(try ModelCredentials.token(expected) == nil)
        #expect(throws: ModelError(.credentialUnavailable)) {
            try ModelCredentials.set(expected, bytes: Data("synthetic".utf8))
        }
    }

    @MainActor private final class Events {
        var values: [Int] = []
    }

    @MainActor @Test func parallelRunsPreserveStreamOrderAndCancelPendingEvents() async {
        let received = Events()
        let stream = OrderedModelStream<Int> { value in received.values.append(value) }
        await withTaskGroup(of: Void.self) { group in
            for producer in 0..<4 {
                group.addTask {
                    for part in 0..<128 {
                        stream.send(producer * 1_000 + part)
                        if part.isMultiple(of: 8) { await Task.yield() }
                    }
                }
            }
        }
        await stream.finish()
        stream.send(999_999)
        #expect(received.values.count == 512)
        for producer in 0..<4 {
            let actual = received.values.filter { $0 / 1_000 == producer }
            #expect(actual == (0..<128).map { producer * 1_000 + $0 })
        }
        let revoked = OrderedModelStream<Int> { value in received.values.append(value) }
        revoked.send(999_999)
        revoked.cancel()
        revoked.send(999_999)
        await revoked.finish()
        #expect(received.values.count == 512)
    }

    @Test func cancelledDeviceGenerationDiscardsLateSnapshots() async throws {
        let values = Mutex([String]())
        let delayed = Mutex<ModelStream?>(nil)
        let (events, started) = AsyncStream<Void>.makeStream()
        let pending = Task {
            defer { started.finish() }
            return try await DeviceInvocation.run(timeout: .seconds(10), stream: { fragment in
                values.withLock { $0.append(fragment) }
                started.yield()
            }) { emit in
                delayed.withLock { $0 = emit }
                emit("started")
                try await Task.sleep(for: .seconds(20))
                throw ModelError(.invalidResponse)
            }
        }
        var iterator = events.makeAsyncIterator()
        _ = try #require(await iterator.next())
        pending.cancel()
        await #expect(throws: ModelError(.cancelled)) { try await pending.value }
        let emit = try #require(delayed.withLock { $0 })
        emit("late")
        #expect(values.withLock { $0 } == ["started"])
    }

    @Test func deviceTimeLimitEndsAWaitingGeneration() async {
        await #expect(throws: ModelError(.timedOut)) {
            try await DeviceInvocation.run(timeout: .milliseconds(50), stream: { _ in }) { _ in
                try await Task.sleep(for: .seconds(20))
                throw ModelError(.invalidResponse)
            }
        }
    }

    @Test func successfulDeviceInvocationDeliversItsEntireStreamBeforeReturning() async throws {
        let values = Mutex([String]())
        let sample = ModelReply(findings: [ModelFinding(statement: "OK", citations: [1])],
                                usage: ModelUsage(inputTokens: 16, outputTokens: 7, estimated: false,
                                                  costUSD: 0, costEstimated: false), receipt: Data())
        let reply = try await DeviceInvocation.run(timeout: .seconds(10), stream: { fragment in
            values.withLock { $0.append(fragment) }
        }) { emit in
            emit("a")
            await Task.yield()
            emit("b")
            return sample
        }
        #expect(reply == sample)
        #expect(values.withLock { $0 } == ["a", "b"])
    }

    @Test func usageCannotShrinkOrZeroOutANonemptyOperation() throws {
        let response = try ProviderFixture.event(ProviderFixture.response, finish: true)
        let noCounters = #"data: {"choices":[],"usage":{"prompt_tokens":0,"completion_tokens":0}}"#
        let valid = #"data: {"choices":[],"usage":{"prompt_tokens":44,"completion_tokens":12,"cost_usd":0.25}}"#
        let lower = #"data: {"choices":[],"usage":{"cost_usd":0.10}}"#
        var parser = ChatResponse(try ProviderFixture.prepared)
        _ = try parser.feed(Data((response + noCounters + "\n\ndata: [DONE]\n\n").utf8))
        let (fallback, _) = try parser.finish()
        #expect(fallback.usage.estimated)
        #expect(fallback.usage.inputTokens > 0 && fallback.usage.outputTokens > 0)
        for decreased in [noCounters, lower] {
            var invalid = ChatResponse(try ProviderFixture.prepared)
            _ = try invalid.feed(Data((response + valid + "\n\n").utf8))
            #expect(throws: ModelError(.invalidResponse)) {
                try invalid.feed(Data((decreased + "\n\n").utf8))
            }
        }
    }
}
