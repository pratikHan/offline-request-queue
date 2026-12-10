import Foundation
import Testing

@testable import Outbox

@Suite struct NetworkPolicyTests {
    @Test func defaultPolicyAllowsAnySatisfiedPath() {
        let policy = NetworkPolicy()
        #expect(policy.allows(.wifi))
        #expect(policy.allows(.cellular))
        #expect(policy.allows(.lowDataWifi))
        #expect(!policy.allows(.offline))
    }

    @Test func restrictionsBlockMatchingPaths() {
        #expect(!NetworkPolicy(allowsCellular: false).allows(.cellular))
        #expect(!NetworkPolicy(allowsExpensive: false).allows(.cellular))
        #expect(!NetworkPolicy(allowsConstrained: false).allows(.lowDataWifi))
        #expect(NetworkPolicy(allowsCellular: false, allowsExpensive: false, allowsConstrained: false).allows(.wifi))

        let hotspot = NetworkPath(isSatisfied: true, isExpensive: true)
        #expect(NetworkPolicy(allowsCellular: false).allows(hotspot))
        #expect(!NetworkPolicy(allowsExpensive: false).allows(hotspot))
    }

    @Test func policyIsAppliedToEveryRequest() async throws {
        let policy = NetworkPolicy(allowsCellular: true, allowsExpensive: false, allowsConstrained: false)
        let harness = try Harness(configuration: .init(retryPolicy: Harness.policy(), networkPolicy: policy))
        try await harness.outbox.enqueue(try post("/comments"), kind: "createComment")
        await harness.outbox.settle()

        let request = try #require(await harness.transport.sent.first?.request)
        #expect(request.allowsCellularAccess)
        #expect(!request.allowsExpensiveNetworkAccess)
        #expect(!request.allowsConstrainedNetworkAccess)
    }
}

@Suite struct OutboxConnectivityTests {
    @Test func nothingIsSentWhileOfflineAndEverythingIsSentOnReconnect() async throws {
        let harness = try Harness()
        await harness.network(.offline)
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        try await harness.outbox.enqueue(try post("/2"), kind: "like")
        await harness.outbox.settle()

        #expect(await harness.transport.sent.isEmpty)
        #expect(try await harness.stored().map(\.attemptCount) == [0, 0], "offline time must not use up attempts")

        await harness.network(.wifi)
        #expect(await harness.transport.sentPaths.sorted() == ["/1", "/2"])
    }

    @Test func retriesThatComeDueWhileOfflineWaitForTheNetwork() async throws {
        let transport = MockTransport { _, attempt in
            if attempt == 1 { throw URLError(.networkConnectionLost) }
            return respond(200)
        }
        let harness = try Harness(transport: transport)
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        await harness.outbox.settle()

        await harness.network(.offline)
        await harness.advance(by: 1_000)
        #expect(await harness.transport.sent.count == 1)

        await harness.network(.wifi)
        #expect(await harness.transport.sent.count == 2)
    }

    @Test func reconnectingSkipsTheBackoffForConnectivityFailures() async throws {
        let transport = MockTransport { _, attempt in
            if attempt == 1 { throw URLError(.notConnectedToInternet) }
            return respond(200)
        }
        let harness = try Harness(transport: transport, configuration: .init(retryPolicy: Harness.policy(base: 60)))
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        await harness.outbox.settle()
        #expect(try await harness.stored().first?.nextAttemptAt == harness.clock.now.addingTimeInterval(60))

        await harness.network(.offline)
        await harness.network(.wifi)

        #expect(await harness.transport.sent.count == 2, "sent again without waiting out the 60 s backoff")
        #expect(try await harness.stored().isEmpty)
    }

    @Test func reconnectingDoesNotSkipServerRequestedBackoff() async throws {
        let transport = MockTransport { _, attempt in respond(attempt == 1 ? 503 : 200) }
        let harness = try Harness(transport: transport, configuration: .init(retryPolicy: Harness.policy(base: 60)))
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        await harness.outbox.settle()

        await harness.network(.offline)
        await harness.network(.wifi)
        #expect(await harness.transport.sent.count == 1, "a 503 is the server's problem, not the connection's")

        await harness.advance(by: 60)
        #expect(await harness.transport.sent.count == 2)
    }

    @Test func disallowedPathHoldsSendsUntilAnAllowedOne() async throws {
        let harness = try Harness(
            configuration: .init(retryPolicy: Harness.policy(), networkPolicy: NetworkPolicy(allowsExpensive: false))
        )
        await harness.network(.cellular)
        try await harness.outbox.enqueue(try post("/upload"), kind: "upload")
        await harness.outbox.settle()
        #expect(await harness.transport.sent.isEmpty)

        await harness.network(.wifi)
        #expect(await harness.transport.sent.count == 1)
    }

    @Test func networkMonitorUpdatesReachTheQueue() async throws {
        let monitor = FakeNetworkMonitor()
        let harness = try Harness(networkMonitor: monitor)
        try await harness.outbox.start()

        monitor.report(.offline)
        #expect(await waitUntil { await harness.outbox.networkPath == .offline })
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        await harness.outbox.settle()
        #expect(await harness.transport.sent.isEmpty)

        monitor.report(.wifi)
        #expect(await waitUntil { await harness.transport.sent.count == 1 })
    }
}

@Suite struct OutboxHostPauseTests {
    @Test func retryAfterPausesEveryRequestToThatHost() async throws {
        let transport = MockTransport { request, attempt in
            request.url?.path == "/first" && attempt == 1 ? respond(429, headers: ["Retry-After": "60"]) : respond(200)
        }
        let harness = try Harness(transport: transport)
        try await harness.outbox.enqueue(try post("/first"), kind: "like")
        await harness.outbox.settle()

        var otherHost = try post("/elsewhere")
        otherHost.url = URL(string: "https://cdn.example.com/elsewhere")
        try await harness.outbox.enqueue(try post("/second"), kind: "like", lane: "unrelated")
        try await harness.outbox.enqueue(otherHost, kind: "upload")
        await harness.outbox.settle()
        #expect(await harness.transport.sentPaths == ["/first", "/elsewhere"])

        await harness.advance(by: 59)
        #expect(await harness.transport.sent.count == 2)

        await harness.advance(by: 1)
        #expect(await harness.transport.sentPaths.suffix(2).sorted() == ["/first", "/second"])
        #expect(try await harness.stored().isEmpty)
    }

    @Test func backoffWithoutRetryAfterOnlyDelaysThatRequest() async throws {
        let transport = MockTransport { request, attempt in
            respond(request.url?.path == "/first" && attempt == 1 ? 503 : 200)
        }
        let harness = try Harness(transport: transport, configuration: .init(retryPolicy: Harness.policy(base: 60)))
        try await harness.outbox.enqueue(try post("/first"), kind: "like")
        await harness.outbox.settle()

        try await harness.outbox.enqueue(try post("/second"), kind: "like")
        await harness.outbox.settle()
        #expect(await harness.transport.sentPaths == ["/first", "/second"])
    }
}
