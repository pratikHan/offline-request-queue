import Foundation

@testable import Outbox

/// A transport that records what it is asked to send and answers from a script.
actor MockTransport: HTTPTransport {
    /// Returns the response for a request. `attempt` counts sends to the same URL, starting at 1.
    typealias Responder = @Sendable (_ request: URLRequest, _ attempt: Int) throws -> HTTPResponse

    struct Sent: Sendable {
        var request: URLRequest
        var body: RequestBody
    }

    private let responder: Responder
    private let gate: Gate?
    private var attemptsByURL: [URL: Int] = [:]
    private(set) var sent: [Sent] = []
    private(set) var current = 0
    private(set) var maxConcurrent = 0

    /// - Parameter gate: If set, every send waits for the gate to open before answering.
    init(gate: Gate? = nil, responder: @escaping Responder = { _, _ in HTTPResponse(statusCode: 200) }) {
        self.gate = gate
        self.responder = responder
    }

    var sentPaths: [String] {
        sent.compactMap { $0.request.url?.path }
    }

    func send(_ request: URLRequest, body: RequestBody) async throws -> HTTPResponse {
        sent.append(Sent(request: request, body: body))
        current += 1
        maxConcurrent = max(maxConcurrent, current)
        defer { current -= 1 }

        await gate?.wait()
        let url = request.url ?? URL(fileURLWithPath: "/")
        let attempt = attemptsByURL[url, default: 0] + 1
        attemptsByURL[url] = attempt
        return try responder(request, attempt)
    }
}

/// Holds callers until `open()` is called.
actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters {
            waiter.resume()
        }
        waiters.removeAll()
    }
}

/// Polls `condition` until it holds, giving up after about two seconds.
func waitUntil(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<2_000 {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return false
}
