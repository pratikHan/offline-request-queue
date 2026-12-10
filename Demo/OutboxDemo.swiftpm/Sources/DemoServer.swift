import Foundation
import Outbox

/// An in-process stand-in for a real API, so the demo runs without a backend.
///
/// It behaves like a well-behaved server: it remembers each `Idempotency-Key` and replays the first
/// response instead of applying a request twice.
actor DemoServer: HTTPTransport {
    struct Stats: Sendable {
        var processed = 0
        var deduplicated = 0
    }

    private var airplaneMode = false
    private var failsWithServerError = false
    private var responsesByKey: [String: HTTPResponse] = [:]
    private var nextCommentID = 1
    private(set) var stats = Stats()

    func setAirplaneMode(_ on: Bool) { airplaneMode = on }

    func setFailsWithServerError(_ on: Bool) { failsWithServerError = on }

    func send(_ request: URLRequest, body: RequestBody) async throws -> HTTPResponse {
        try await Task.sleep(nanoseconds: 600_000_000)
        if airplaneMode {
            throw URLError(.notConnectedToInternet)
        }
        if failsWithServerError {
            return HTTPResponse(statusCode: 503)
        }

        let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? UUID().uuidString
        if let earlier = responsesByKey[key] {
            stats.deduplicated += 1
            return earlier
        }
        let response = handle(path: request.url?.path ?? "", body: bodyData(body))
        responsesByKey[key] = response
        stats.processed += 1
        return response
    }

    private func handle(path: String, body: Data) -> HTTPResponse {
        if path.hasSuffix("/like") {
            return HTTPResponse(statusCode: 200)
        }
        if path.hasSuffix("/comments") {
            let text = (try? JSONDecoder().decode(CommentPayload.self, from: body))?.text ?? ""
            // A permanent failure, to show dead-lettering: the server rejects empty or "spam" text.
            if text.trimmingCharacters(in: .whitespaces).isEmpty || text.lowercased().contains("spam") {
                return HTTPResponse(statusCode: 422)
            }
            defer { nextCommentID += 1 }
            return HTTPResponse(statusCode: 201, body: Data(#"{"id":\#(nextCommentID)}"#.utf8))
        }
        return HTTPResponse(statusCode: 404)
    }

    private func bodyData(_ body: RequestBody) -> Data {
        switch body {
        case .none: Data()
        case .data(let data): data
        case .file(let url): (try? Data(contentsOf: url)) ?? Data()
        }
    }
}

struct CommentPayload: Codable {
    var text: String
}

/// A network monitor driven by the demo's airplane-mode switch instead of the real network.
final class DemoNetwork: NetworkMonitor, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [AsyncStream<NetworkPath>.Continuation] = []
    private var current = NetworkPath(isSatisfied: true)

    func paths() -> AsyncStream<NetworkPath> {
        AsyncStream { continuation in
            lock.lock()
            continuations.append(continuation)
            let path = current
            lock.unlock()
            continuation.yield(path)
        }
    }

    func setOnline(_ online: Bool) {
        lock.lock()
        current = NetworkPath(isSatisfied: online)
        let path = current
        let listeners = continuations
        lock.unlock()
        for continuation in listeners {
            continuation.yield(path)
        }
    }
}
