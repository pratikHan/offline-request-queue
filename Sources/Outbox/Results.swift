import Foundation

/// Something that happened in the queue (FR-21). Observe with ``Outbox/events``.
public enum QueueEvent: Sendable {
    /// A request was saved to the queue.
    case enqueued(QueuedRequest)
    /// A send attempt started.
    case started(QueuedRequest)
    /// The server accepted the request.
    case succeeded(QueuedRequest, HTTPResponse)
    /// An attempt failed and the request will be sent again at `retryAt`.
    case failed(QueuedRequest, SendFailure, retryAt: Date)
    /// The request failed permanently or ran out of retries.
    case deadLettered(QueuedRequest, SendFailure)
    /// The request was removed without being sent, by ``Outbox/cancel(_:)``, ``Outbox/purge()``,
    /// or a ``Dedupe/replaceQueued(_:)`` enqueue.
    case cancelled(QueuedRequest)
    /// Sending stopped because credentials are missing. See ``Outbox/resume()``.
    case pausedForAuthentication
    /// Sending resumed after a pause for authentication.
    case resumed
}

/// The final result of a request, passed to the handler registered for its kind (FR-22).
public struct RequestResult: Sendable {
    /// How a request ended.
    public enum Outcome: Sendable {
        /// The server accepted the request with this response.
        case success(HTTPResponse)
        /// The request was dead-lettered after this failure.
        case failure(SendFailure)
    }

    /// The request, including the ``QueuedRequest/metadata`` given at enqueue time.
    public let request: QueuedRequest

    /// How it ended.
    public let outcome: Outcome

    init?(_ request: QueuedRequest) {
        switch request.state {
        case .succeeded:
            guard let response = request.response else { return nil }
            outcome = .success(response)
        case .deadLettered:
            outcome = .failure(request.lastFailure ?? .transport(code: URLError.Code.unknown.rawValue))
        case .pending, .inFlight:
            return nil
        }
        self.request = request
    }
}

/// Handles the result of requests of one kind. See ``Outbox/on(_:perform:)``.
public typealias ResultHandler = @Sendable (RequestResult) async -> Void

/// Fans events out to every subscriber of ``Outbox/events``.
final class EventBroadcaster: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<QueueEvent>.Continuation] = [:]

    func stream() -> AsyncStream<QueueEvent> {
        AsyncStream { continuation in
            let id = UUID()
            lock.lock()
            continuations[id] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                self?.remove(id)
            }
        }
    }

    func yield(_ event: QueueEvent) {
        lock.lock()
        let current = Array(continuations.values)
        lock.unlock()
        for continuation in current {
            continuation.yield(event)
        }
    }

    private func remove(_ id: UUID) {
        lock.lock()
        continuations[id] = nil
        lock.unlock()
    }

    deinit {
        for continuation in continuations.values {
            continuation.finish()
        }
    }
}
