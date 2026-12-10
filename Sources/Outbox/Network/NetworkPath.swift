import Foundation

/// A snapshot of the device's network connection.
public struct NetworkPath: Sendable, Hashable {
    /// Whether the system reports a usable route. A satisfied path is a hint, not proof: a captive
    /// portal or a dead server still looks satisfied.
    public var isSatisfied: Bool

    /// Whether the path goes over a cellular interface.
    public var usesCellular: Bool

    /// Whether the system considers the path expensive, such as cellular or a personal hotspot.
    public var isExpensive: Bool

    /// Whether the user has turned on Low Data Mode for the path.
    public var isConstrained: Bool

    /// Creates a path.
    public init(isSatisfied: Bool, usesCellular: Bool = false, isExpensive: Bool = false, isConstrained: Bool = false) {
        self.isSatisfied = isSatisfied
        self.usesCellular = usesCellular
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }
}

/// Which kinds of network the queue may use (FR-11). Mirrors the matching `URLRequest` settings,
/// which are also applied to every request so the system enforces them mid-flight.
public struct NetworkPolicy: Sendable, Hashable {
    /// Whether requests may be sent over cellular.
    public var allowsCellular: Bool

    /// Whether requests may be sent over expensive paths, such as cellular or a personal hotspot.
    public var allowsExpensive: Bool

    /// Whether requests may be sent while Low Data Mode is on.
    public var allowsConstrained: Bool

    /// Creates a policy. By default every kind of network is allowed.
    public init(allowsCellular: Bool = true, allowsExpensive: Bool = true, allowsConstrained: Bool = true) {
        self.allowsCellular = allowsCellular
        self.allowsExpensive = allowsExpensive
        self.allowsConstrained = allowsConstrained
    }

    /// Whether requests may be sent over `path`.
    public func allows(_ path: NetworkPath) -> Bool {
        path.isSatisfied
            && (allowsCellular || !path.usesCellular)
            && (allowsExpensive || !path.isExpensive)
            && (allowsConstrained || !path.isConstrained)
    }

    func apply(to request: inout URLRequest) {
        request.allowsCellularAccess = allowsCellular
        request.allowsExpensiveNetworkAccess = allowsExpensive
        request.allowsConstrainedNetworkAccess = allowsConstrained
    }
}
