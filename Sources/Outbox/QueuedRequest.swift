import Foundation

/// A request waiting in the queue, as it is stored on disk.
///
/// This is a plain, serializable snapshot of the HTTP request plus the bookkeeping the queue needs.
/// It holds no closures, so it can outlive the process that created it. The body is kept
/// separately by the ``QueueStore`` so that large uploads never have to be loaded into memory.
public struct QueuedRequest: Codable, Sendable, Identifiable, Hashable {
    /// Where a request is in its lifecycle.
    public enum State: String, Codable, Sendable {
        /// Waiting to be sent, either for the first time or for a retry.
        case pending
        /// Handed to the transport. Found in this state at launch, it means the app died mid-request.
        case inFlight
        /// Failed permanently or ran out of retries. Kept until the app retries or cancels it.
        case deadLettered
        /// Sent successfully. Kept only until the result handler for its kind has run, so the
        /// result survives a crash in between.
        case succeeded
    }

    /// Unique identifier, also used to name the request's files.
    public let id: UUID

    /// Value sent in the `Idempotency-Key` header. Generated once and never changed, so every
    /// retry, including retries after a relaunch, carries the same key.
    public let idempotencyKey: String

    /// Position in the queue, assigned at enqueue time. Lower values were enqueued earlier.
    public let sequence: UInt64

    /// When the request was enqueued. Used for ordering ties and for max-age expiry.
    public let enqueuedAt: Date

    /// Caller-defined category used to route results to handlers, for example `"createComment"`.
    public var kind: String

    /// Ordering lane. Requests in the same lane are sent one at a time, in order.
    public var lane: String?

    /// Caller-defined key that lets a newer request replace or drop an already-queued one.
    public var dedupeKey: String?

    /// Caller-defined values used to match results back to app state.
    public var metadata: [String: String]

    /// HTTP method, for example `"POST"`.
    public var method: String

    /// Destination URL.
    public var url: URL

    /// HTTP headers to send. Credentials are injected at send time, not stored here.
    public var headers: [String: String]

    /// Lifecycle state.
    public var state: State

    /// Number of send attempts made so far.
    public var attemptCount: Int

    /// Earliest time the next attempt may start, or `nil` to send as soon as possible.
    public var nextAttemptAt: Date?

    /// Why the most recent attempt failed, or `nil` if no attempt has failed.
    public var lastFailure: SendFailure?

    /// The server's response, kept while a ``State/succeeded`` request waits for its result handler.
    public var response: HTTPResponse?

    /// When the result handler was told this request was dead-lettered, or `nil` if it has not been.
    public var resultDeliveredAt: Date?

    /// Creates a queued request.
    public init(
        id: UUID = UUID(),
        idempotencyKey: String = UUID().uuidString,
        sequence: UInt64,
        enqueuedAt: Date = Date(),
        kind: String,
        lane: String? = nil,
        dedupeKey: String? = nil,
        metadata: [String: String] = [:],
        method: String,
        url: URL,
        headers: [String: String] = [:],
        state: State = .pending,
        attemptCount: Int = 0,
        nextAttemptAt: Date? = nil,
        lastFailure: SendFailure? = nil,
        response: HTTPResponse? = nil,
        resultDeliveredAt: Date? = nil
    ) {
        self.id = id
        self.idempotencyKey = idempotencyKey
        self.sequence = sequence
        self.enqueuedAt = enqueuedAt
        self.kind = kind
        self.lane = lane
        self.dedupeKey = dedupeKey
        self.metadata = metadata
        self.method = method
        self.url = url
        self.headers = headers
        self.state = state
        self.attemptCount = attemptCount
        self.nextAttemptAt = nextAttemptAt
        self.lastFailure = lastFailure
        self.response = response
        self.resultDeliveredAt = resultDeliveredAt
    }
}
