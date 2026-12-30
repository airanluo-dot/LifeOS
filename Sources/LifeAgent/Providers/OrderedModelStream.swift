import Foundation

/// One queue per active run. A single main-actor consumer preserves every producer's
/// order, unlike scheduling an unstructured main-actor task for each fragment.
@MainActor
public final class OrderedModelStream<Event: Sendable>: Sendable {
    private nonisolated let input: AsyncStream<Event>.Continuation
    private let consumer: Task<Void, Never>

    public init(_ receive: @escaping @MainActor @Sendable (Event) -> Void) {
        let (events, queue) = AsyncStream<Event>.makeStream()
        input = queue
        consumer = Task { @MainActor in
            for await event in events {
                guard !Task.isCancelled else { return }
                receive(event)
            }
        }
    }

    public nonisolated func send(_ event: Event) { input.yield(event) }

    /// Prevent queued events from a closed or revoked run from reaching the next window.
    public func cancel() {
        consumer.cancel()
        input.finish()
    }

    /// Drain outstanding events when the caller needs a final, complete snapshot.
    public func finish() async {
        input.finish()
        await consumer.value
    }

    deinit {
        consumer.cancel()
        input.finish()
    }
}

/// Foundation Models can take time to stop after cancellation. A worker has access
/// only to the event queue. The awaiting caller alone publishes provisional text,
/// so a late result or snapshot can never reach a retried or closed operation.
enum DeviceInvocation {
    private enum Event: Sendable {
        case text(String)
        case result(ModelReply)
        case failure(ModelError)
    }

    static func run(timeout: Duration, stream: @escaping ModelStream,
                    generate: @escaping @Sendable (@escaping ModelStream) async throws -> ModelReply) async throws -> ModelReply {
        guard !Task.isCancelled else { throw ModelError(.cancelled) }
        let end = ContinuousClock.now.advanced(by: timeout)
        let (events, output) = AsyncStream<Event>.makeStream()
        let worker = Task {
            defer { output.finish() }
            do {
                try Task.checkCancellation()
                let reply = try await generate { fragment in
                    if !fragment.isEmpty && !Task.isCancelled { output.yield(.text(fragment)) }
                }
                output.yield(.result(reply))
            } catch let issue as ModelError {
                output.yield(.failure(issue))
            } catch is CancellationError {
                output.yield(.failure(ModelError(.cancelled)))
            } catch {
                output.yield(.failure(ModelError(.invalidResponse)))
            }
        }
        let timer = Task {
            do {
                try await Task.sleep(until: end, clock: .continuous)
                output.yield(.failure(ModelError(.timedOut)))
                output.finish()
            } catch { /* A terminal result already arrived. */ }
        }
        defer { output.finish(); worker.cancel(); timer.cancel() }
        for await event in events {
            guard !Task.isCancelled else { throw ModelError(.cancelled) }
            guard ContinuousClock.now < end else { throw ModelError(.timedOut) }
            switch event {
            case .text(let text): stream(text)
            case .failure(let error): throw error
            case .result(let reply): return reply
            }
        }
        throw ModelError(.cancelled)
    }
}
