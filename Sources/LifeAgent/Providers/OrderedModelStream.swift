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
