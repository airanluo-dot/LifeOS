#if os(macOS)
import Foundation

/// No direct network fallback. XPC connection failure after a POST was dispatched
/// requires reconciliation even if the service exited before sending the first byte.
enum IsolatedTransport {
    private final class Receiver: NSObject, NetworkReceiving, Sendable {
        let sink: AsyncStream<NetworkPacket>.Continuation
        init(_ sink: AsyncStream<NetworkPacket>.Continuation) { self.sink = sink }

        func receiveEvent(_ packet: Data) {
            guard packet.count <= 524_288,
                  let value = try? PropertyListDecoder().decode(NetworkPacket.self, from: packet)
            else { sink.finish(); return }
            sink.yield(value)
        }
    }

    // The only concurrent operation on the connection is invalidation from a cancellation handler.
    private final class Link: @unchecked Sendable {
        let connection = NSXPCConnection(serviceName: NetworkPeer.service)
        func cancel() { connection.invalidate() }
    }

    static func execute(_ request: TransportRequest, authorize: ModelAuthorization,
                        consume: @escaping @Sendable (Data) throws -> Void) async throws {
        let serviceURL = Bundle.main.bundleURL.appendingPathComponent(NetworkPeer.bundlePath)
        let requirement = try NetworkPeer.requirement(at: serviceURL, identifier: NetworkPeer.service)
        let (events, sink) = AsyncStream<NetworkPacket>.makeStream()
        let link = Link()
        let connection = link.connection
        connection.setCodeSigningRequirement(requirement)
        connection.remoteObjectInterface = NSXPCInterface(with: NetworkRequesting.self)
        connection.exportedInterface = NSXPCInterface(with: NetworkReceiving.self)
        connection.exportedObject = Receiver(sink)
        connection.invalidationHandler = { sink.finish() }
        connection.interruptionHandler = { sink.finish() }
        connection.resume()
        defer {
            link.cancel()
            sink.finish()
        }
        guard let remote = connection.remoteObjectProxyWithErrorHandler({ _ in sink.finish() }) as? NetworkRequesting
        else { throw ModelError(.unavailable) }
        let encoded = try PropertyListEncoder().encode(request)
        let deadline = ContinuousClock.now.advanced(by: .seconds(request.timeout + 5))
        let watchdog = Task {
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
                link.cancel()
                sink.finish()
            } catch { /* Service replied. */ }
        }
        defer { watchdog.cancel() }
        try await withTaskCancellationHandler {
            var sent = false
            var total = 0
            remote.handshake()
            for await event in events {
                if Task.isCancelled { break }
                if ContinuousClock.now >= deadline { break }
                switch event {
                case .ready:
                    guard !sent else {
                        throw ModelError(request.operation == .chat ? .outcomeUnknown : .invalidResponse)
                    }
                    try await authorize()
                    try Task.checkCancellation()
                    // The app may have slept while checking the current grant.
                    // Do not dispatch an expired request to the service on wake.
                    guard ContinuousClock.now < deadline else { throw ModelError(.timedOut) }
                    sent = true
                    remote.performRequest(encoded)
                case let .data(chunk):
                    guard sent else { throw ModelError(.invalidResponse) }
                    guard chunk.count <= request.maxBytes - total else {
                        throw ModelError(request.operation == .chat ? .outcomeUnknown : .tooLarge)
                    }
                    total += chunk.count
                    try consume(chunk)
                case let .failure(error):
                    guard sent else { throw ModelError(.invalidResponse) }
                    throw error
                case .complete:
                    guard sent else { throw ModelError(.invalidResponse) }
                    return
                }
            }
            if sent && request.operation == .chat { throw ModelError(.outcomeUnknown) }
            if Task.isCancelled { throw ModelError(.cancelled) }
            throw ModelError(ContinuousClock.now >= deadline ? .timedOut : .unavailable)
        } onCancel: {
            link.cancel()
            sink.finish()
        }
    }
}
#endif
