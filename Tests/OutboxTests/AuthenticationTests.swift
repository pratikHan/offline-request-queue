import Foundation
import Testing

@testable import Outbox

/// The app's current access token, and how often it was refreshed.
actor TokenStore {
    private(set) var token: String
    private(set) var refreshCount = 0
    var refreshFails = false
    private let refreshGate: Gate?

    init(token: String = "token-1", refreshGate: Gate? = nil) {
        self.token = token
        self.refreshGate = refreshGate
    }

    func setToken(_ token: String) { self.token = token }

    func setRefreshFails(_ fails: Bool) { refreshFails = fails }

    func refresh() async throws {
        refreshCount += 1
        await refreshGate?.wait()
        if refreshFails { throw URLError(.userAuthenticationRequired) }
        token = "token-\(refreshCount + 1)"
    }
}

extension Outbox.Configuration {
    /// A configuration that adds `tokens`' current token to every attempt and refreshes it on `401`.
    static func authenticated(
        _ tokens: TokenStore,
        refreshes: Bool = true,
        maxConcurrentRequests: Int = 4
    ) -> Self {
        Self(
            retryPolicy: Harness.policy(),
            maxConcurrentRequests: maxConcurrentRequests,
            adapter: { request in
                var request = request
                request.setValue("Bearer \(await tokens.token)", forHTTPHeaderField: "Authorization")
                return request
            },
            refreshCredentials: refreshes ? refresher(for: tokens) : nil
        )
    }

    private static func refresher(for tokens: TokenStore) -> CredentialRefresher {
        { try await tokens.refresh() }
    }
}

/// Answers `401` unless the request carries `validToken`.
func requireToken(_ validToken: String) -> MockTransport.Responder {
    { request, _ in
        respond(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(validToken)" ? 200 : 401)
    }
}

func authorizationHeaders(_ transport: MockTransport) async -> [String?] {
    await transport.sent.map { $0.request.value(forHTTPHeaderField: "Authorization") }
}

@Suite struct HeaderStrippingTests {
    @Test func credentialsAreNotWrittenToDisk() async throws {
        let harness = try Harness()
        await harness.network(.offline)
        var request = try post("/comments")
        request.setValue("Bearer secret", forHTTPHeaderField: "authorization")
        request.setValue("session=abc", forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let id = try await harness.outbox.enqueue(request, kind: "createComment")

        let stored = try #require(try await harness.stored().first)
        #expect(stored.headers == ["Content-Type": "application/json"])
        let file = try String(contentsOf: harness.store.recordURL(for: id), encoding: .utf8)
        #expect(!file.contains("secret"))
        #expect(!file.contains("session=abc"))
    }

    @Test func strippedHeadersAreConfigurable() async throws {
        let harness = try Harness(
            configuration: .init(retryPolicy: Harness.policy(), strippedHeaders: ["X-API-Key"])
        )
        await harness.network(.offline)
        var request = try post("/comments")
        request.setValue("key", forHTTPHeaderField: "x-api-key")
        request.setValue("Bearer kept", forHTTPHeaderField: "Authorization")
        try await harness.outbox.enqueue(request, kind: "createComment")

        #expect(try await harness.stored().first?.headers == ["Authorization": "Bearer kept"])
    }
}

@Suite struct AdapterTests {
    @Test func adapterAddsTheCurrentTokenToEveryAttempt() async throws {
        let tokens = TokenStore(token: "token-1")
        let transport = MockTransport { _, attempt in respond(attempt == 1 ? 503 : 200) }
        let harness = try Harness(transport: transport, configuration: .authenticated(tokens))
        try await harness.outbox.enqueue(try post("/comments"), kind: "createComment")
        await harness.outbox.settle()

        await tokens.setToken("token-2")
        await harness.advance(by: 2)

        #expect(await authorizationHeaders(transport) == ["Bearer token-1", "Bearer token-2"])
    }

    @Test func adapterSeesTheIdempotencyKeyAndStoredHeaders() async throws {
        let seen = Seen()
        let harness = try Harness(
            configuration: .init(
                retryPolicy: Harness.policy(),
                adapter: { request in
                    await seen.record(request)
                    return request
                }
            )
        )
        var request = try post("/comments")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        try await harness.outbox.enqueue(request, kind: "createComment")
        await harness.outbox.settle()

        let adapted = try #require(await seen.requests.first)
        #expect(adapted.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(adapted.value(forHTTPHeaderField: "Idempotency-Key") != nil)
    }

    @Test func throwingAdapterPausesTheQueueWithoutUsingAnAttempt() async throws {
        let signedIn = Flag()
        let harness = try Harness(
            configuration: .init(
                retryPolicy: Harness.policy(),
                adapter: { request in
                    guard await signedIn.value else { throw URLError(.userAuthenticationRequired) }
                    return request
                }
            )
        )
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        try await harness.outbox.enqueue(try post("/2"), kind: "like")
        await harness.outbox.settle()

        #expect(await harness.outbox.isPausedForAuthentication)
        #expect(await harness.transport.sent.isEmpty)
        #expect(try await harness.stored().map(\.attemptCount).allSatisfy { $0 == 0 })
        #expect(try await harness.stored().map(\.state).allSatisfy { $0 == .pending })

        await signedIn.set(true)
        await harness.outbox.resume()
        await harness.outbox.settle()
        #expect(await !harness.outbox.isPausedForAuthentication)
        #expect(await harness.transport.sent.count == 2)
    }
}

@Suite struct UnauthorizedTests {
    @Test func unauthorizedRefreshesAndRetriesOnce() async throws {
        let tokens = TokenStore(token: "expired")
        let harness = try Harness(
            transport: MockTransport(responder: requireToken("token-2")), configuration: .authenticated(tokens))
        try await harness.outbox.enqueue(try post("/comments"), kind: "createComment")
        await harness.outbox.settle()

        #expect(await tokens.refreshCount == 1)
        #expect(await authorizationHeaders(harness.transport) == ["Bearer expired", "Bearer token-2"])
        #expect(try await harness.stored().isEmpty)
    }

    @Test func secondUnauthorizedAfterARefreshIsDeadLettered() async throws {
        let tokens = TokenStore()
        let harness = try Harness(
            transport: MockTransport { _, _ in respond(401) }, configuration: .authenticated(tokens))
        try await harness.outbox.enqueue(try post("/admin"), kind: "admin")
        await harness.outbox.settle()

        #expect(await tokens.refreshCount == 1)
        #expect(await harness.transport.sent.count == 2)
        let stored = try #require(try await harness.stored().first)
        #expect(stored.state == .deadLettered)
        #expect(stored.lastFailure == .http(statusCode: 401, retryAfter: nil))
        #expect(await !harness.outbox.isPausedForAuthentication)
    }

    @Test func failedRefreshPausesTheWholeQueue() async throws {
        let tokens = TokenStore(token: "expired")
        await tokens.setRefreshFails(true)
        let transport = MockTransport { request, _ in
            respond(request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh" ? 200 : 401)
        }
        let harness = try Harness(transport: transport, configuration: .authenticated(tokens, maxConcurrentRequests: 1))
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        try await harness.outbox.enqueue(try post("/2"), kind: "like")
        await harness.outbox.settle()

        #expect(await harness.outbox.isPausedForAuthentication)
        #expect(await harness.transport.sentPaths == ["/1"], "nothing else is sent while signed out")
        let first = try #require(try await harness.stored().first)
        #expect(first.state == .pending)

        // The user signs in again.
        await tokens.setToken("fresh")
        await harness.outbox.resume()
        await harness.outbox.settle()
        #expect(await harness.transport.sentPaths == ["/1", "/1", "/2"])
        #expect(try await harness.stored().isEmpty)
    }

    @Test func requestResumedAfterAFailedRefreshCanRefreshAgain() async throws {
        let tokens = TokenStore(token: "expired")
        await tokens.setRefreshFails(true)
        let harness = try Harness(
            transport: MockTransport(responder: requireToken("token-3")),
            configuration: .authenticated(tokens)
        )
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        await harness.outbox.settle()
        #expect(await harness.outbox.isPausedForAuthentication)

        // Signed in again, but the server still rejects the token: one more refresh, then success.
        await tokens.setRefreshFails(false)
        await harness.outbox.resume()
        await harness.outbox.settle()

        #expect(await tokens.refreshCount == 2)
        #expect(
            await authorizationHeaders(harness.transport) == ["Bearer expired", "Bearer expired", "Bearer token-3"])
        #expect(try await harness.stored().isEmpty)
    }

    @Test func concurrentUnauthorizedResponsesShareOneRefresh() async throws {
        let refreshGate = Gate()
        let tokens = TokenStore(token: "expired", refreshGate: refreshGate)
        let harness = try Harness(
            transport: MockTransport(responder: requireToken("token-2")), configuration: .authenticated(tokens))
        for index in 1...3 {
            try await harness.outbox.enqueue(try post("/\(index)"), kind: "like")
        }
        #expect(
            await waitUntil {
                let refreshes = await tokens.refreshCount
                let sent = await harness.transport.sent.count
                return refreshes == 1 && sent == 3
            }
        )

        await refreshGate.open()
        await harness.outbox.settle()

        #expect(await tokens.refreshCount == 1)
        #expect(await harness.transport.sent.count == 6)
        #expect(try await harness.stored().isEmpty)
    }

    @Test func withoutARefreshHandlerUnauthorizedIsPermanent() async throws {
        let tokens = TokenStore()
        let harness = try Harness(
            transport: MockTransport { _, _ in respond(401) },
            configuration: .authenticated(tokens, refreshes: false)
        )
        try await harness.outbox.enqueue(try post("/comments"), kind: "createComment")
        await harness.outbox.settle()

        #expect(await harness.transport.sent.count == 1)
        #expect(try await harness.stored().first?.state == .deadLettered)
        #expect(await !harness.outbox.isPausedForAuthentication)
    }
}

actor Seen {
    private(set) var requests: [URLRequest] = []
    func record(_ request: URLRequest) { requests.append(request) }
}

actor Flag {
    private(set) var value = false
    func set(_ value: Bool) { self.value = value }
}
