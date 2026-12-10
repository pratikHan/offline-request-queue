import Foundation

/// Sends one HTTP request. ``URLSessionTransport`` is the default; replace it in tests.
public protocol HTTPTransport: Sendable {
    /// Sends `request` with `body` and returns the response for any HTTP status code.
    ///
    /// Throw a `URLError` for transport failures such as no connection or a timeout. Do not throw
    /// for HTTP error statuses; the queue classifies those itself.
    func send(_ request: URLRequest, body: RequestBody) async throws -> HTTPResponse
}

/// An HTTP response.
public struct HTTPResponse: Codable, Sendable, Hashable {
    /// The HTTP status code.
    public var statusCode: Int

    /// Response headers.
    public var headers: [String: String]

    /// Response body.
    public var body: Data

    /// Creates a response.
    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    /// Returns the value of a header, matching the name case-insensitively.
    public func value(forHeader name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// Sends requests with a `URLSession`. Bodies stored as files are streamed from disk.
public struct URLSessionTransport: HTTPTransport {
    /// The session used to send requests.
    public let session: URLSession

    /// Creates a transport that uses `session`.
    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// Sends the request and converts the result to an ``HTTPResponse``.
    public func send(_ request: URLRequest, body: RequestBody) async throws -> HTTPResponse {
        let (data, response): (Data, URLResponse)
        switch body {
        case .none:
            (data, response) = try await session.data(for: request)
        case .data(let bodyData):
            (data, response) = try await session.upload(for: request, from: bodyData)
        case .file(let url):
            (data, response) = try await session.upload(for: request, fromFile: url)
        }

        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        var headers: [String: String] = [:]
        for case (let name as String, let value as String) in http.allHeaderFields {
            headers[name] = value
        }
        return HTTPResponse(statusCode: http.statusCode, headers: headers, body: data)
    }
}
