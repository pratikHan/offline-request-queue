import Foundation

@testable import Outbox

/// A clock that only moves when a test calls `advance(by:)`.
final class TestClock: OutboxClock, @unchecked Sendable {
    private typealias Sleeper = (deadline: Date, continuation: CheckedContinuation<Void, any Error>)

    private let lock = NSLock()
    private var current: Date
    private var sleepers: [UUID: Sleeper] = [:]

    init(now: Date = Date(timeIntervalSinceReferenceDate: 0)) {
        current = now
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current.addTimeInterval(seconds)
        let due = sleepers.filter { $0.value.deadline <= current }
        for id in due.keys {
            sleepers[id] = nil
        }
        lock.unlock()

        for sleeper in due.values {
            sleeper.continuation.resume()
        }
    }

    func sleep(until deadline: Date) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                register(id: id, deadline: deadline, continuation: continuation)
            }
        } onCancel: {
            cancel(id: id)
        }
    }

    private func register(id: UUID, deadline: Date, continuation: CheckedContinuation<Void, any Error>) {
        lock.lock()
        defer { lock.unlock() }
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
        } else if deadline <= current {
            continuation.resume()
        } else {
            sleepers[id] = (deadline, continuation)
        }
    }

    private func cancel(id: UUID) {
        lock.lock()
        let sleeper = sleepers.removeValue(forKey: id)
        lock.unlock()
        sleeper?.continuation.resume(throwing: CancellationError())
    }
}
