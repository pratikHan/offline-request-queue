import Foundation

@testable import Outbox

/// Wraps a store and fails inserts on demand, to test what happens when a write is lost.
actor FailingStore: QueueStore {
    struct InsertFailed: Error {}

    private let base: any QueueStore
    var failsInserts = false

    init(_ base: any QueueStore) {
        self.base = base
    }

    func setFailsInserts(_ value: Bool) {
        failsInserts = value
    }

    func loadAll() async throws -> [QueuedRequest] { try await base.loadAll() }

    func insert(_ request: QueuedRequest, body: Data?) async throws {
        if failsInserts { throw InsertFailed() }
        try await base.insert(request, body: body)
    }

    func update(_ request: QueuedRequest) async throws { try await base.update(request) }

    func remove(id: UUID) async throws { try await base.remove(id: id) }

    func body(for id: UUID) async throws -> RequestBody { try await base.body(for: id) }
}
