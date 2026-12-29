import Dispatch
import Foundation
import Synchronization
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

    @Test func errorsNeverContainServiceTextOrTriggerRedirects() async throws {
        for (status, expected) in [
            (307, ModelError(.redirectDenied, httpStatus: 307)),
            (401, ModelError(.rejected, httpStatus: 401)),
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

    @Test func preflightRejectionAndConnectionFailureAreDistinct() async throws {
        let reserved = try LoopbackFixture(listening: false)
        defer { reserved.release() }
        let gateway = ModelGateway()
        let prepared = try gateway.prepare(profile: reserved.profile, request: ProviderFixture.request())
        await #expect(throws: ReviewError.revoked) {
            try await gateway.perform(prepared, authorize: { throw ReviewError.revoked })
        }
        await #expect(throws: ModelError(.offline)) { try await gateway.perform(prepared, authorize: {}) }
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
