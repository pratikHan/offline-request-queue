import Foundation

/// The time source the queue uses for backoff and expiry. Replace it in tests to control time.
///
/// Times are `Date`s because retry times and enqueue times are written to disk and must stay
/// meaningful across relaunches and reboots.
public protocol OutboxClock: Sendable {
    /// The current time.
    var now: Date { get }

    /// Suspends until `deadline`, or throws `CancellationError` if the task is cancelled first.
    func sleep(until deadline: Date) async throws
}

/// The wall clock.
public struct SystemClock: OutboxClock {
    /// Creates a system clock.
    public init() {}

    /// The current time.
    public var now: Date { Date() }

    /// Sleeps until `deadline`. Returns immediately if it has already passed.
    public func sleep(until deadline: Date) async throws {
        let seconds = deadline.timeIntervalSinceNow
        guard seconds > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}
