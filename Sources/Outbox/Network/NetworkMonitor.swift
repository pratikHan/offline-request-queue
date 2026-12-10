import Foundation
import Network

/// Reports network changes to the queue (FR-10). ``SystemNetworkMonitor`` is the default; replace
/// it in tests to simulate going offline and back online.
public protocol NetworkMonitor: Sendable {
    /// Returns a stream that yields the current path and then every change to it. The stream stops
    /// monitoring when it is cancelled.
    func paths() -> AsyncStream<NetworkPath>
}

/// Watches the network with `NWPathMonitor`.
public struct SystemNetworkMonitor: NetworkMonitor {
    /// Creates a monitor.
    public init() {}

    /// Starts an `NWPathMonitor` that runs until the stream is cancelled.
    public func paths() -> AsyncStream<NetworkPath> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                continuation.yield(NetworkPath(path))
            }
            continuation.onTermination = { _ in
                monitor.cancel()
            }
            monitor.start(queue: DispatchQueue(label: "Outbox.SystemNetworkMonitor"))
        }
    }
}

extension NetworkPath {
    init(_ path: NWPath) {
        self.init(
            isSatisfied: path.status == .satisfied,
            usesCellular: path.usesInterfaceType(.cellular),
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained
        )
    }
}
