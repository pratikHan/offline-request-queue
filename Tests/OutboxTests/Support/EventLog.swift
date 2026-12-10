import Foundation

@testable import Outbox

/// Records an `Outbox.events` stream as short labels such as `"started /1"`.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    private var task: Task<Void, Never>?

    init(_ stream: AsyncStream<QueueEvent>) {
        task = Task { [weak self] in
            for await event in stream {
                self?.append(event.label)
            }
        }
    }

    deinit {
        task?.cancel()
    }

    var labels: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    /// Waits until at least `count` events arrived, then returns them all.
    func labels(count: Int) async -> [String] {
        _ = await waitUntil { self.labels.count >= count }
        return labels
    }

    private func append(_ label: String) {
        lock.lock()
        storage.append(label)
        lock.unlock()
    }
}

extension QueueEvent {
    var label: String {
        switch self {
        case .enqueued(let request): "enqueued \(request.url.path)"
        case .started(let request): "started \(request.url.path)"
        case .succeeded(let request, let response): "succeeded \(request.url.path) \(response.statusCode)"
        case .failed(let request, _, _): "failed \(request.url.path)"
        case .deadLettered(let request, _): "deadLettered \(request.url.path)"
        case .cancelled(let request): "cancelled \(request.url.path)"
        case .pausedForAuthentication: "paused"
        case .resumed: "resumed"
        }
    }
}

/// Collects values passed to `@Sendable` closures, such as result handlers.
actor Recorder<Value: Sendable> {
    private(set) var values: [Value] = []
    func record(_ value: Value) { values.append(value) }
}
