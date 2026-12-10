import Foundation

/// Decides what happens after a failed send (FR-15). ``ExponentialBackoff`` is the default.
public protocol RetryPolicy: Sendable {
    /// Returns whether to retry `request` after `failure`, and when.
    ///
    /// `request.attemptCount` already includes the attempt that just failed.
    func decision(for failure: SendFailure, request: QueuedRequest, now: Date) -> RetryDecision
}

/// The outcome of a ``RetryPolicy`` decision.
public enum RetryDecision: Sendable, Hashable {
    /// Send again after this many seconds.
    case retry(after: TimeInterval)
    /// Stop trying and move the request to the dead-letter list.
    case deadLetter
}

/// Exponential backoff with full jitter, a cap, an attempt limit, and a maximum age (FR-12, FR-13).
///
/// After attempt `n` fails, the delay is a random value between zero and
/// `min(maxDelay, baseDelay * 2^(n-1))`. A `Retry-After` header on a `429` or `503` replaces the
/// computed delay. A request is dead-lettered when the failure is permanent, when it has used
/// `maxAttempts` attempts, or when the next attempt would fall after its `maxAge`.
public struct ExponentialBackoff: RetryPolicy {
    /// Upper bound of the first delay, in seconds.
    public var baseDelay: TimeInterval

    /// Largest delay, in seconds, before jitter. Does not limit `Retry-After`.
    public var maxDelay: TimeInterval

    /// Total attempts allowed, including the first.
    public var maxAttempts: Int

    /// Seconds after enqueue when a request stops being retried.
    public var maxAge: TimeInterval

    /// Picks the jittered delay from a range. Replaced in tests.
    var random: @Sendable (ClosedRange<TimeInterval>) -> TimeInterval = { TimeInterval.random(in: $0) }

    /// Creates a policy. The defaults retry for up to 3 days with delays of up to 5 minutes.
    public init(
        baseDelay: TimeInterval = 1,
        maxDelay: TimeInterval = 300,
        maxAttempts: Int = 10,
        maxAge: TimeInterval = 3 * 24 * 60 * 60
    ) {
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.maxAttempts = maxAttempts
        self.maxAge = maxAge
    }

    /// Applies the rules described on ``ExponentialBackoff``.
    public func decision(for failure: SendFailure, request: QueuedRequest, now: Date) -> RetryDecision {
        guard failure.isRetryable, request.attemptCount < maxAttempts else {
            return .deadLetter
        }
        let delay = serverRequestedDelay(for: failure) ?? jitteredDelay(afterAttempt: request.attemptCount)
        guard now.addingTimeInterval(delay) <= request.enqueuedAt.addingTimeInterval(maxAge) else {
            return .deadLetter
        }
        return .retry(after: delay)
    }

    private func serverRequestedDelay(for failure: SendFailure) -> TimeInterval? {
        guard case .http(let statusCode, let retryAfter?) = failure, statusCode == 429 || statusCode == 503 else {
            return nil
        }
        return retryAfter
    }

    private func jitteredDelay(afterAttempt attempt: Int) -> TimeInterval {
        let exponent = Double(max(attempt - 1, 0))
        let cap = min(maxDelay, baseDelay * pow(2, exponent))
        return random(0...max(cap, 0))
    }
}

extension RetryPolicy where Self == ExponentialBackoff {
    /// Exponential backoff with full jitter. See ``ExponentialBackoff``.
    public static func exponential(
        base: TimeInterval = 1,
        max: TimeInterval = 300,
        maxAttempts: Int = 10,
        maxAge: TimeInterval = 3 * 24 * 60 * 60
    ) -> ExponentialBackoff {
        ExponentialBackoff(baseDelay: base, maxDelay: max, maxAttempts: maxAttempts, maxAge: maxAge)
    }
}
