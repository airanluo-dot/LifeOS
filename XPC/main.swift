import Foundation
import Synchronization

/// This target links no LifeCore or LifeAgent product. It has its own sandbox and container.
/// The weak NSXPCConnection supports concurrent invalidation. Mutable state is held in a mutex.
private final class NetworkWorker: NSObject, NetworkRequesting, @unchecked Sendable {
    private struct State {
        var ready = false
        var stopped = false
        var job: Task<Void, Never>?
    }
    private let state = Mutex(State())
    private weak var connection: NSXPCConnection?

    init(_ connection: NSXPCConnection) { self.connection = connection }

    func handshake() {
        let fresh = state.withLock { entry in
            guard !entry.ready, !entry.stopped else { return false }
            entry.ready = true
            return true
        }
        guard fresh else { cancel(); return }
        do { try emit(.ready) } catch { cancel() }
    }

    func performRequest(_ packet: Data) {
        guard packet.count <= 1_100_000,
              let request = try? PropertyListDecoder().decode(TransportRequest.self, from: packet)
        else { cancel(); return }
        let accepted = state.withLock { entry in
            guard entry.ready, !entry.stopped, entry.job == nil else { return false }
            entry.job = Task { [weak self] in
                guard let self else { return }
                do {
                    try await DirectTransport.execute(request) { [weak self] chunk in
                        guard let self else { throw ModelError(.cancelled) }
                        for offset in stride(from: 0, to: chunk.count, by: 131_072) {
                            try Task.checkCancellation()
                            try self.emit(.data(Data(chunk.dropFirst(offset).prefix(131_072))))
                        }
                    }
                    try self.emit(.complete)
                } catch let error as ModelError {
                    try? self.emit(.failure(error))
                } catch {
                    try? self.emit(.failure(ModelError(request.operation == .chat ? .outcomeUnknown : .unavailable)))
                }
            }
            return true
        }
        if !accepted { cancel() }
    }

    private func emit(_ packet: NetworkPacket) throws {
        guard !state.withLock({ $0.stopped }), let connection,
              let sink = connection.remoteObjectProxyWithErrorHandler({ [weak self] _ in self?.cancel() })
                as? NetworkReceiving else { throw ModelError(.cancelled) }
        sink.receiveEvent(try PropertyListEncoder().encode(packet))
    }

    func cancel() {
        let job = state.withLock { entry -> Task<Void, Never>? in
            entry.stopped = true
            defer { entry.job = nil }
            return entry.job
        }
        job?.cancel()
        connection?.invalidate()
    }
}

private final class NetworkListener: NSObject, NSXPCListenerDelegate {
    private let hostRequirement: String

    init(hostRequirement: String) { self.hostRequirement = hostRequirement }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // The service singleton is backed by xpc_main, not a connection. Set the
        // requirement on each suspended peer before exporting or resuming it.
        connection.setCodeSigningRequirement(hostRequirement)
        let worker = NetworkWorker(connection)
        connection.exportedInterface = NSXPCInterface(with: NetworkRequesting.self)
        connection.exportedObject = worker
        connection.remoteObjectInterface = NSXPCInterface(with: NetworkReceiving.self)
        connection.invalidationHandler = { [weak worker] in worker?.cancel() }
        connection.interruptionHandler = { [weak worker] in worker?.cancel() }
        connection.resume()
        return true
    }
}

let appURL = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
guard let requirement = try? NetworkPeer.requirement(at: appURL, identifier: NetworkPeer.app)
else { exit(70) }
private let delegate = NetworkListener(hostRequirement: requirement)
let listener = NSXPCListener.service()
listener.delegate = delegate
withExtendedLifetime(delegate) { listener.resume() }
