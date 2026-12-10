import Foundation

/// Persistent storage for queued requests.
///
/// ``FileQueueStore`` is the default implementation. Custom stores must make every write durable
/// before returning: once `insert` returns, the request has to survive the app being killed.
public protocol QueueStore: Sendable {
    /// Returns every stored request, ordered by ``QueuedRequest/sequence``.
    ///
    /// Called once at launch. Implementations should clean up anything a crash left half-written.
    func loadAll() async throws -> [QueuedRequest]

    /// Stores a new request and its body.
    ///
    /// - Throws: ``QueueStoreError/duplicateID(_:)`` if a request with the same ID is stored.
    func insert(_ request: QueuedRequest, body: Data?) async throws

    /// Replaces a stored request's fields, keeping its body.
    ///
    /// - Throws: ``QueueStoreError/notFound(_:)`` if no request with that ID is stored.
    func update(_ request: QueuedRequest) async throws

    /// Deletes a request and its body. Does nothing if the request is not stored.
    func remove(id: UUID) async throws

    /// Returns the body stored for a request.
    ///
    /// - Throws: ``QueueStoreError/notFound(_:)`` if no request with that ID is stored.
    func body(for id: UUID) async throws -> RequestBody
}

/// A stored request body.
public enum RequestBody: Sendable, Hashable {
    /// The request has no body.
    case none
    /// A small body, held in memory.
    case data(Data)
    /// A large body, kept in a file owned by the store. Valid until the request is removed.
    case file(URL)
}

/// Errors thrown by a ``QueueStore``.
public enum QueueStoreError: Error, Sendable, Hashable {
    /// A request with this ID is already stored.
    case duplicateID(UUID)
    /// No request with this ID is stored.
    case notFound(UUID)
}
