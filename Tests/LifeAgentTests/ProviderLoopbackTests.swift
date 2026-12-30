import Dispatch
import Foundation
import Synchronization
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LifeAgent
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// A one-request fixture bound only to the numeric IPv4 loopback on an ephemeral port.
/// Uses real sockets and URLSession, no API key, no model, no persistent files or remote service.
private struct LoopbackFixture {
    private enum Failure: Error { case socket }
    private let descriptor: Int32
    let endpoint: String

    init(listening: Bool = true) throws {
        #if os(Linux)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { throw Failure.socket }
        var address = sockaddr_in()
        #if !os(Linux)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let success = withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                bind(fd, sock, size) == 0 && getsockname(fd, sock, &size) == 0
            }
        }
        guard success, !listening || listen(fd, 1) == 0 else {
            close(fd)
            throw Failure.socket
        }
        self.descriptor = fd
        self.endpoint = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/v1"
    }

    func release() { close(descriptor) }

    var hasPendingConnection: Bool {
        var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        return poll(&ready, 1, 0) > 0 && (ready.revents & Int16(POLLIN)) != 0
    }

    var profile: ModelProfile { ModelProfile(provider: .lmStudio, endpoint: endpoint, model: "local-mock", timeoutSeconds: 10) }

    func serve(status: Int = 200, headers: [String] = [], first: Data, second: Data? = nil,
               gate: DispatchSemaphore? = nil, keepAlive: Bool = false) -> AsyncStream<Data> {
        let (requests, continuation) = AsyncStream<Data>.makeStream()
        let listener = descriptor
        DispatchQueue.global(qos: .userInitiated).async {
            defer { close(listener); continuation.finish() }
            var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 10_000) > 0 else { return }
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            #if !os(Linux)
            var noPipe: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noPipe, socklen_t(MemoryLayout<Int32>.size))
            #endif
            let received = Self.readRequest(client)
            continuation.yield(received)
            let fields = ["HTTP/1.1 \(status) Fixture",
                          "Content-Length: \(first.count + (second?.count ?? 0))",
                          keepAlive ? "Connection: keep-alive" : "Connection: close"] + headers
            let head = fields.joined(separator: "\r\n") + "\r\n\r\n"
            Self.writeAll(Data(head.utf8) + first, to: client)
            if let gate {
                guard gate.wait(timeout: .now() + .seconds(10)) == .success else { return }
            }
            if let second { Self.writeAll(second, to: client) }
        }
        return requests
    }

    private static func readRequest(_ fd: Int32) -> Data {
        var data = Data()
        let boundary = Data("\r\n\r\n".utf8)
        var buffer = [UInt8](repeating: 0, count: 8_192)
        while data.count < 262_144 {
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 5_000) > 0 else { break }
            let count = recv(fd, &buffer, 8_192, 0)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
            if let range = data.range(of: boundary) {
                let raw = String(decoding: data.prefix(upTo: range.lowerBound), as: UTF8.self).lowercased()
                let header = raw.components(separatedBy: "\r\n").first { $0.hasPrefix("content-length:") }
                let length = Int(header?.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces) ?? "") ?? 0
                if data.count - range.upperBound >= length { break }
            }
        }
        return data
    }

    private static func writeAll(_ bytes: Data, to fd: Int32) {
        bytes.withUnsafeBytes { raw in
            guard let pointer = raw.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                #if os(Linux)
                let count = send(fd, pointer.advanced(by: offset), bytes.count - offset, Int32(MSG_NOSIGNAL))
                #else
                let count = send(fd, pointer.advanced(by: offset), bytes.count - offset, 0)
                #endif
                guard count > 0 else { return }
                offset += count
            }
        }
    }
}

@Suite("Provider HTTP loopback")
struct ProviderLoopbackTests {
    @Test func persistentConnectionsKeepConcurrentResultsSeparate() async throws {
        let first = try LoopbackFixture()
        let second = try LoopbackFixture()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); gate.signal() }
        let one = first.serve(first: Data(#"{"data":[{"id":"alpha"}]}"#.utf8), gate: gate, keepAlive: true)
        let two = second.serve(first: Data(#"{"data":[{"id":"beta"}]}"#.utf8), gate: gate, keepAlive: true)
        let gateway = ModelGateway(credentialScope: UUID())
        async let alice = gateway.discover(profile: first.profile, authorize: {})
        async let bob = gateway.discover(profile: second.profile, authorize: {})
        let replies = try await (alice, bob)
        #expect(replies.0 == ["alpha"] && replies.1 == ["beta"])
        for source in [one, two] {
            var iterator = source.makeAsyncIterator()
            let wire = String(decoding: try #require(await iterator.next()), as: UTF8.self)
            #expect(!wire.lowercased().contains("authorization:"))
        }
    }

    @Test func modelDiscoveryUsesNoInferenceOrCredentials() async throws {
        let server = try LoopbackFixture()
        let requests = server.serve(headers: ["Content-Type: application/json"], first: Data(
            #"{"data":[{"id":"zeta"},{"id":"alpha"},{"id":"alpha"}]}"#.utf8))
        let profile = ModelProfile(provider: .compatible, endpoint: server.endpoint)
        let ids = try await ModelGateway().discover(profile: profile, authorize: {})
        #expect(ids == ["alpha", "zeta"])
        var received = requests.makeAsyncIterator()
        let wire = String(decoding: try #require(await received.next()), as: UTF8.self)
        #expect(wire.hasPrefix("GET /v1/models "))
        #expect(!wire.lowercased().contains("authorization:"))
        #expect(!wire.contains("先试两周"))
    }

    @Test func streamArrivesBeforeCompletionAndBodyMatchesApproval() async throws {
        let server = try LoopbackFixture()
        let gateway = ModelGateway()
        let prepared = try gateway.prepare(profile: server.profile, request: ProviderFixture.request())
        let first = try ProviderFixture.event(#"{"findings":[{"statement":"仅支"#)
        let second = try ProviderFixture.event(#"持试行","citations":[1]}]}"#, finish: true)
        let usage = #"data: {"choices":[],"usage":{"prompt_tokens":92,"completion_tokens":16}}"#
        let end = second + usage + "\n\ndata: [DONE]\n\n"
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let requests = server.serve(headers: ["Content-Type: text/event-stream"], first: Data(first.utf8),
                                    second: Data(end.utf8), gate: gate)
        let approved = Mutex(0)
        let visible = Mutex("")
        let result = try await gateway.perform(prepared, authorize: {
            approved.withLock { $0 += 1 }
        }, stream: { delta in
            visible.withLock { $0 += delta }
            gate.signal()
        })
        #expect(approved.withLock { $0 } == 1)
        #expect(visible.withLock { $0 } == "仅支持试行")
        #expect(result.usage.inputTokens == 92 && result.usage.outputTokens == 16)
        #expect(!result.usage.estimated && result.usage.costUSD == nil)
        #expect(result.findings.first?.citations == [1])
        var received = requests.makeAsyncIterator()
        let wire = try #require(await received.next())
        let endHeader = try #require(wire.range(of: Data("\r\n\r\n".utf8)))
        let headers = String(decoding: wire[..<endHeader.lowerBound], as: UTF8.self)
        #expect(headers.hasPrefix("POST /v1/chat/completions "))
        #expect(headers.lowercased().contains("idempotency-key: " + prepared.id.uuidString.lowercased()))
        #expect(wire[endHeader.upperBound...] == prepared.payload)
    }

    @Test func gatewayKeepsReportedChargeWhenBodyIsInvalidOrStreamDoesNotFinish() async throws {
        let charge = #"data: {"choices":[],"usage":{"cost_usd":0.25}}"# + "\n\n"
        for complete in [true, false] {
            let server = try LoopbackFixture()
            let gateway = ModelGateway()
            let prepared = try gateway.prepare(profile: server.profile, request: ProviderFixture.request())
            let body: String
            if complete {
                body = try ProviderFixture.event(#"{"findings":[]}"#, finish: true) + charge + "data: [DONE]\n\n"
            } else { body = charge }
            let requests = server.serve(headers: ["Content-Type: text/event-stream"], first: Data(body.utf8))
            let expected = ModelError(complete ? .invalidResponse : .outcomeUnknown, reportedCostUSD: 0.25)
            await #expect(throws: expected) { try await gateway.perform(prepared, authorize: {}) }
            var received = requests.makeAsyncIterator()
            let wire = String(decoding: try #require(await received.next()), as: UTF8.self)
            #expect(wire.hasPrefix("POST /v1/chat/completions "))
            #expect(!wire.lowercased().contains("authorization:"))
        }
    }

    @Test func errorsNeverContainServiceTextOrTriggerRedirects() async throws {
        for (status, expected) in [
            (307, ModelError(.redirectDenied, httpStatus: 307)),
            (401, ModelError(.rejected, httpStatus: 401)),
            (408, ModelError(.outcomeUnknown, httpStatus: 408)),
            (409, ModelError(.outcomeUnknown, httpStatus: 409)),
            (429, ModelError(.rateLimited, httpStatus: 429, retryAfterSeconds: 4)),
            (503, ModelError(.outcomeUnknown, httpStatus: 503))
        ] {
            let server = try LoopbackFixture()
            let prepared = try ModelGateway().prepare(profile: server.profile, request: ProviderFixture.request())
            let headers = status == 401 ? [#"WWW-Authenticate: Basic realm="Synthetic""#]
                                        : ["Retry-After: 4", "Location: http://127.0.0.1:1/"]
            let requests = server.serve(status: status, headers: headers, first: Data("NEVER DISCLOSE RAW BODY".utf8))
            await #expect(throws: expected) { try await ModelGateway().perform(prepared, authorize: {}) }
            var received = requests.makeAsyncIterator()
            #expect(await received.next() != nil)
        }
    }

    @Test func concurrentRedirectDecisionsNeverReachTheSecondService() async throws {
        let prohibited = try LoopbackFixture()
        defer { prohibited.release() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for status in [301, 302, 303, 307, 308] {
                group.addTask {
                    let fixture = try LoopbackFixture()
                    let headers = ["Location: \(prohibited.endpoint)/blocked"]
                    _ = fixture.serve(status: status, headers: headers, first: Data("PRIVATE".utf8))
                    let gateway = ModelGateway()
                    let preview = try gateway.prepare(profile: fixture.profile, request: ProviderFixture.request())
                    let issue = ModelError(.redirectDenied, httpStatus: status)
                    await #expect(throws: issue) { try await gateway.perform(preview, authorize: {}) }
                }
            }
            try await group.waitForAll()
        }
        let missing = try LoopbackFixture()
        _ = missing.serve(status: 307, first: Data())
        await #expect(throws: ModelError(.redirectDenied, httpStatus: 307)) {
            try await ModelGateway().discover(profile: missing.profile, authorize: {})
        }
        #expect(!prohibited.hasPendingConnection)
    }

    @Test func cancellingWhileRedirectBodyFinishesLeavesTheSessionUsable() async throws {
        let prohibited = try LoopbackFixture()
        defer { prohibited.release() }
        let first = try LoopbackFixture()
        let gateway = ModelGateway()
        let preview = try gateway.prepare(profile: first.profile, request: ProviderFixture.request())
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let requests = first.serve(status: 307, headers: ["Location: \(prohibited.endpoint)/blocked"],
                                   first: Data("body".utf8), second: Data("end".utf8), gate: gate)
        let pending = Task { try await gateway.perform(preview, authorize: {}) }
        var iterator = requests.makeAsyncIterator()
        _ = try #require(await iterator.next())
        gate.signal()
        pending.cancel()
        do {
            _ = try await pending.value
            Issue.record("A cancelled or rejected redirect must not succeed.")
        } catch let issue as ModelError {
            #expect(issue.kind == .outcomeUnknown || issue.kind == .redirectDenied)
        }

        let fresh = try LoopbackFixture()
        _ = fresh.serve(first: Data(#"{"data":[{"id":"available"}]}"#.utf8))
        let models = try await gateway.discover(profile: fresh.profile, authorize: {})
        #expect(models == ["available"])
        #expect(!prohibited.hasPendingConnection)
    }

    @Test func rateLimitDelaysRespectUnitsAndSchedulerLimits() async throws {
        let gateway = ModelGateway()
        for (header, delay) in [
            ("Retry-After: Sun, 06 Nov 1994 08:49:37 GMT", 0),
            ("retry-after-ms: 1501", 2),
            ("Retry-After: 900000", 604_800)
        ] {
            let server = try LoopbackFixture()
            let prepared = try gateway.prepare(profile: server.profile, request: ProviderFixture.request())
            _ = server.serve(status: 429, headers: [header], first: Data("NEVER COPY".utf8))
            let issue = ModelError(.rateLimited, httpStatus: 429, retryAfterSeconds: delay)
            await #expect(throws: issue) { try await gateway.perform(prepared, authorize: {}) }
        }
    }

    @Test func malformedPartialAndCompleteResponsesHaveDifferentRecoveryRules() async throws {
        let gateway = ModelGateway()
        let invalid = try ProviderFixture.event(#"{"findings":[]}"#, finish: true) + "data: [DONE]\n\n"
        let limited = #"data: {"error":{"code":"rate_limit_exceeded","retry_after":23,"message":"PRIVATE"}}"# + "\n\n"
        let partial = try ProviderFixture.event(#"{"findings":["#)
        let hidden = #"data: {"choices":[{"delta":{"reasoning_content":"hidden"}}]}"# + "\n\n"
        let noTrailer = try ProviderFixture.event(ProviderFixture.response, finish: true)
        for (body, issue) in [
            (partial + "data: {broken\n\n", ModelError(.outcomeUnknown)),
            (noTrailer + "data: {broken\n\n", ModelError(.outcomeUnknown)),
            (partial + limited, ModelError(.outcomeUnknown)),
            (hidden + limited, ModelError(.outcomeUnknown)),
            (invalid, ModelError(.invalidResponse)),
            (limited, ModelError(.rateLimited, retryAfterSeconds: 23))
        ] {
            let server = try LoopbackFixture()
            let prepared = try gateway.prepare(profile: server.profile, request: ProviderFixture.request())
            _ = server.serve(headers: ["Content-Type: text/event-stream"], first: Data(body.utf8))
            await #expect(throws: issue) { try await gateway.perform(prepared, authorize: {}) }
        }
    }

    @Test func preflightRejectionAndConnectionFailureAreDistinct() async throws {
        let reserved = try LoopbackFixture(listening: false)
        defer { reserved.release() }
        let gateway = ModelGateway()
        let prepared = try gateway.prepare(profile: reserved.profile, request: ProviderFixture.request())
        await #expect(throws: ReviewError.revoked) {
            try await gateway.perform(prepared, authorize: { throw ReviewError.revoked })
        }
        #if os(macOS)
        let clock = ContinuousClock()
        let start = clock.now
        #endif
        do {
            _ = try await gateway.perform(prepared, authorize: {})
            Issue.record("An unlistened socket cannot produce a reply.")
        } catch let error as ModelError {
            // Darwin can silently drop SYNs on a bound, unlistened socket. If no
            // refusal arrived before the deadline, the POST must stay unresolved.
            #if os(macOS)
            if error.kind == .outcomeUnknown {
                #expect(start.duration(to: clock.now) >= .seconds(reserved.profile.timeoutSeconds - 1))
                return
            }
            #endif
            #expect(error == ModelError(.offline))
        }
    }

    @Test func offlineNeedsPositiveEvidenceBeforeAutomaticRetry() {
        for code in [URLError.Code.cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet] {
            #expect(DirectTransport.failureKind(code, posting: true, responded: false, sent: 0) == .offline)
            #expect(DirectTransport.failureKind(code, posting: true, responded: true, sent: 0) == .outcomeUnknown)
            #expect(DirectTransport.failureKind(code, posting: true, responded: false, sent: 1) == .outcomeUnknown)
            #expect(DirectTransport.failureKind(code, posting: true, responded: false, sent: -1) == .outcomeUnknown)
        }
        for code in [URLError.Code.timedOut, .cancelled, .networkConnectionLost] {
            #expect(DirectTransport.failureKind(code, posting: true, responded: false, sent: 0) == .outcomeUnknown)
        }
    }

    @Test func cancellationAfterDispatchCannotBeRetriedAsOffline() async throws {
        let server = try LoopbackFixture()
        let prepared = try ModelGateway().prepare(profile: server.profile, request: ProviderFixture.request())
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let requests = server.serve(headers: ["Content-Type: text/event-stream"], first: Data(": live\n\n".utf8),
                                    second: Data("data: [DONE]\n\n".utf8), gate: gate)
        let pending = Task { try await ModelGateway().perform(prepared, authorize: {}) }
        var received = requests.makeAsyncIterator()
        _ = try #require(await received.next())
        pending.cancel()
        await #expect(throws: ModelError(.outcomeUnknown)) { try await pending.value }
    }

    @Test func timedOutInferenceIsUncertain() async throws {
        let server = try LoopbackFixture()
        var profile = server.profile
        profile.timeoutSeconds = 1
        let prepared = try ModelGateway().prepare(profile: profile, request: ProviderFixture.request())
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let requests = server.serve(headers: ["Content-Type: text/event-stream"], first: Data(": live\n\n".utf8),
                                    second: Data("data: [DONE]\n\n".utf8), gate: gate)
        await #expect(throws: ModelError(.outcomeUnknown)) {
            try await ModelGateway().perform(prepared, authorize: {})
        }
        var received = requests.makeAsyncIterator()
        #expect(await received.next() != nil)
    }

    @Test func serviceProbeNeverSucceedsInDirectProcess() async {
        await #expect(throws: ModelError(.unavailable)) { try await ModelGateway().verifyIsolation() }
    }
}
