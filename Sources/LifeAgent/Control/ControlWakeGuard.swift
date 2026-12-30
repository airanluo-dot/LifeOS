import Foundation
import Synchronization

/// One local automatic review, including all executions covered by it.
/// A sleep event or clock gap permanently invalidates this in-memory guard.
final class ControlWakeGuard: Sendable {
    private let interrupted = Mutex(false)
    private let elapsed: @Sendable () -> (continuous: Duration, awake: Duration)

    init() {
        // Bracket the continuous interval with the awake interval. A process
        // descheduled between clock reads can only underestimate a sleep, not
        // turn an ordinary busy machine into a false positive.
        let awake = SuspendingClock.now
        let continuous = ContinuousClock.now
        elapsed = {
            let total = continuous.duration(to: .now)
            return (total, awake.duration(to: .now))
        }
    }

    init(elapsed: @escaping @Sendable () -> (continuous: Duration, awake: Duration)) {
        self.elapsed = elapsed
    }

    func interrupt() { interrupted.withLock { $0 = true } }

    var valid: Bool {
        let sample = elapsed()
        return interrupted.withLock { stopped in
            if sample.continuous - sample.awake >= .milliseconds(100) { stopped = true }
            return !stopped
        }
    }
}
