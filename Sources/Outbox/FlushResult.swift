/// What happened during ``Outbox/flush()``.
public struct FlushResult: Sendable, Hashable {
    /// Requests the server accepted.
    public var succeeded: Int

    /// Attempts that failed and were scheduled to be retried.
    public var failed: Int

    /// Requests that failed permanently or ran out of retries.
    public var deadLettered: Int

    /// Requests still waiting to be sent when the flush returned, for example because the server
    /// asked for a delay, the network is unavailable, or the queue is paused for authentication.
    public var remaining: Int

    /// Creates a result.
    public init(succeeded: Int, failed: Int, deadLettered: Int, remaining: Int) {
        self.succeeded = succeeded
        self.failed = failed
        self.deadLettered = deadLettered
        self.remaining = remaining
    }
}
