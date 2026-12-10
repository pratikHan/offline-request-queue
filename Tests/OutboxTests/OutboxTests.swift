import Foundation
import Testing

@testable import Outbox

/// An `Outbox` wired to a real `FileQueueStore` in a temporary directory, a `TestClock`, and a
/// `MockTransport`.
struct Harness {
    let temp = TemporaryDirectory()
    let clock = TestClock()
    let store: FileQueueStore
    let transport: MockTransport
    let outbox: Outbox

    init(
        transport: MockTransport = MockTransport(),
        inlineBodyLimit: Int = 64 * 1024,
        configuration: Outbox.Configuration = Outbox.Configuration(retryPolicy: Harness.policy()),
        networkMonitor: (any NetworkMonitor)? = nil
    ) throws {
        store = try FileQueueStore(directory: temp.url, inlineBodyLimit: inlineBodyLimit)
        self.transport = transport
        outbox = Outbox(
            store: store,
            transport: transport,
            configuration: configuration,
            networkMonitor: networkMonitor,
            clock: clock
        )
    }

    /// Reports a network change to the queue directly, then waits for it to act on it.
    func network(_ path: NetworkPath) async {
        await outbox.networkPathChanged(path)
        await outbox.settle()
    }

    /// Backoff without randomness: each delay is the top of its jitter range.
    static func policy(
        base: TimeInterval = 2,
        max: TimeInterval = 300,
        maxAttempts: Int = 10,
        maxAge: TimeInterval = 1_000_000
    ) -> ExponentialBackoff {
        var policy = ExponentialBackoff(baseDelay: base, maxDelay: max, maxAttempts: maxAttempts, maxAge: maxAge)
        policy.random = { $0.upperBound }
        return policy
    }

    /// Advances the clock, then waits for the queue to send whatever became due.
    func advance(by seconds: TimeInterval) async {
        clock.advance(by: seconds)
        await outbox.settle()
    }

    func stored() async throws -> [QueuedRequest] {
        try await store.loadAll()
    }
}

func post(_ path: String, body: String? = nil) throws -> URLRequest {
    var request = URLRequest(url: try #require(URL(string: "https://api.example.com\(path)")))
    request.httpMethod = "POST"
    request.httpBody = body.map { Data($0.utf8) }
    return request
}

func respond(_ statusCode: Int, headers: [String: String] = [:]) -> HTTPResponse {
    HTTPResponse(statusCode: statusCode, headers: headers)
}

@Suite struct OutboxSendingTests {
    @Test func sendsTheRequestAndRemovesItOnSuccess() async throws {
        let harness = try Harness()
        var request = try post("/comments", body: #"{"text":"hi"}"#)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        try await harness.outbox.enqueue(request, kind: "createComment")
        await harness.outbox.settle()

        let sent = try #require(await harness.transport.sent.first)
        #expect(sent.request.httpMethod == "POST")
        #expect(sent.request.url == request.url)
        #expect(sent.request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(sent.body == .data(Data(#"{"text":"hi"}"#.utf8)))
        #expect(try await harness.stored().isEmpty)
        #expect(try await harness.outbox.queuedRequests().isEmpty)
    }

    @Test func enqueueStoresTheRequestBeforeReturning() async throws {
        let gate = Gate()
        let harness = try Harness(transport: MockTransport(gate: gate))

        let id = try await harness.outbox.enqueue(
            try post("/comments"), kind: "createComment", metadata: ["local": "1"])

        let stored = try #require(try await harness.stored().first)
        #expect(stored.id == id)
        #expect(stored.kind == "createComment")
        #expect(stored.metadata == ["local": "1"])
        await gate.open()
        await harness.outbox.settle()
    }

    @Test func largeBodiesAreUploadedFromTheirFile() async throws {
        let harness = try Harness(inlineBodyLimit: 4)
        try await harness.outbox.enqueue(try post("/upload", body: "a large body"), kind: "upload")
        await harness.outbox.settle()

        let sent = try #require(await harness.transport.sent.first)
        guard case .file(let url) = sent.body else {
            Issue.record("expected a file body, got \(sent.body)")
            return
        }
        #expect(url.deletingLastPathComponent() == harness.store.bodiesDirectory)
    }

    @Test func rejectsRequestsThatCannotBeStored() async throws {
        let harness = try Harness()
        var noURL = try post("/x")
        noURL.url = nil
        var stream = try post("/x")
        stream.httpBodyStream = InputStream(data: Data())

        await #expect(throws: OutboxError.missingURL) { try await harness.outbox.enqueue(noURL, kind: "k") }
        await #expect(throws: OutboxError.bodyStreamNotSupported) {
            try await harness.outbox.enqueue(stream, kind: "k")
        }
        #expect(try await harness.stored().isEmpty)
    }
}

@Suite struct OutboxLaneTests {
    @Test func requestsInALaneAreSentOneAtATimeInOrder() async throws {
        let harness = try Harness()
        for path in ["/1", "/2", "/3"] {
            try await harness.outbox.enqueue(try post(path), kind: "edit", lane: "post-1")
        }
        await harness.outbox.settle()

        #expect(await harness.transport.sentPaths == ["/1", "/2", "/3"])
        #expect(await harness.transport.maxConcurrent == 1)
    }

    @Test func separateLanesRunInParallelUpToTheLimit() async throws {
        let gate = Gate()
        let harness = try Harness(
            transport: MockTransport(gate: gate),
            configuration: .init(retryPolicy: Harness.policy(), maxConcurrentRequests: 2)
        )
        for index in 1...5 {
            try await harness.outbox.enqueue(try post("/\(index)"), kind: "like")
        }

        #expect(await waitUntil { await harness.transport.current == 2 })
        #expect(await harness.transport.sent.count == 2)

        await gate.open()
        await harness.outbox.settle()
        #expect(await harness.transport.sent.count == 5)
        #expect(await harness.transport.maxConcurrent == 2)
    }

    @Test func permanentFailureDeadLettersAndStopsItsLane() async throws {
        let transport = MockTransport { request, _ in respond(request.url?.path == "/a1" ? 400 : 200) }
        let harness = try Harness(transport: transport)
        let failing = try await harness.outbox.enqueue(try post("/a1"), kind: "edit", lane: "a")
        try await harness.outbox.enqueue(try post("/a2"), kind: "edit", lane: "a")
        try await harness.outbox.enqueue(try post("/b1"), kind: "edit", lane: "b")
        await harness.outbox.settle()

        #expect(await harness.transport.sentPaths.sorted() == ["/a1", "/b1"])
        let stored = try await harness.stored()
        #expect(stored.map(\.url.path) == ["/a1", "/a2"])
        #expect(stored.first?.id == failing)
        #expect(stored.first?.state == .deadLettered)
        #expect(stored.first?.lastFailure == .http(statusCode: 400, retryAfter: nil))
        #expect(stored.last?.state == .pending)
    }

    @Test func skipPolicyKeepsTheLaneMoving() async throws {
        let transport = MockTransport { request, _ in respond(request.url?.path == "/a1" ? 400 : 200) }
        let harness = try Harness(
            transport: transport,
            configuration: .init(retryPolicy: Harness.policy(), laneFailurePolicy: .skip)
        )
        try await harness.outbox.enqueue(try post("/a1"), kind: "edit", lane: "a")
        try await harness.outbox.enqueue(try post("/a2"), kind: "edit", lane: "a")
        await harness.outbox.settle()

        #expect(await harness.transport.sentPaths == ["/a1", "/a2"])
        #expect(try await harness.stored().map(\.state) == [.deadLettered])
    }
}

@Suite struct OutboxRetryTests {
    @Test func retryableFailureIsSentAgainAfterBackoff() async throws {
        let transport = MockTransport { _, attempt in respond(attempt == 1 ? 503 : 200) }
        let harness = try Harness(transport: transport)
        try await harness.outbox.enqueue(try post("/comments"), kind: "createComment")
        await harness.outbox.settle()

        let waiting = try #require(try await harness.stored().first)
        #expect(waiting.state == .pending)
        #expect(waiting.attemptCount == 1)
        #expect(waiting.lastFailure == .http(statusCode: 503, retryAfter: nil))
        #expect(waiting.nextAttemptAt == harness.clock.now.addingTimeInterval(2))

        await harness.advance(by: 1.9)
        #expect(await harness.transport.sent.count == 1)

        await harness.advance(by: 0.1)
        #expect(await harness.transport.sent.count == 2)
        #expect(try await harness.stored().isEmpty)
    }

    @Test func transportErrorsAreRetried() async throws {
        let transport = MockTransport { _, attempt in
            if attempt == 1 { throw URLError(.notConnectedToInternet) }
            return respond(201)
        }
        let harness = try Harness(transport: transport)
        try await harness.outbox.enqueue(try post("/comments"), kind: "createComment")
        await harness.outbox.settle()

        let waiting = try #require(try await harness.stored().first)
        #expect(waiting.lastFailure == .transport(code: URLError.Code.notConnectedToInternet.rawValue))

        await harness.advance(by: 2)
        #expect(try await harness.stored().isEmpty)
    }

    @Test func retryAfterHeaderOverridesBackoff() async throws {
        let transport = MockTransport { _, attempt in
            attempt == 1 ? respond(429, headers: ["retry-after": "120"]) : respond(200)
        }
        let harness = try Harness(transport: transport)
        try await harness.outbox.enqueue(try post("/comments"), kind: "createComment")
        await harness.outbox.settle()

        await harness.advance(by: 119)
        #expect(await harness.transport.sent.count == 1)
        await harness.advance(by: 1)
        #expect(await harness.transport.sent.count == 2)
    }

    @Test func laterRequestsInALaneWaitBehindARetry() async throws {
        let transport = MockTransport { request, attempt in
            respond(request.url?.path == "/1" && attempt == 1 ? 500 : 200)
        }
        let harness = try Harness(transport: transport)
        try await harness.outbox.enqueue(try post("/1"), kind: "edit", lane: "a")
        try await harness.outbox.enqueue(try post("/2"), kind: "edit", lane: "a")
        await harness.outbox.settle()
        #expect(await harness.transport.sentPaths == ["/1"])

        await harness.advance(by: 2)
        #expect(await harness.transport.sentPaths == ["/1", "/1", "/2"])
    }

    @Test func deadLettersAfterMaxAttempts() async throws {
        let harness = try Harness(
            transport: MockTransport { _, _ in respond(500) },
            configuration: .init(retryPolicy: Harness.policy(maxAttempts: 2))
        )
        try await harness.outbox.enqueue(try post("/comments"), kind: "createComment")
        await harness.outbox.settle()
        await harness.advance(by: 2)
        await harness.advance(by: 1_000)

        #expect(await harness.transport.sent.count == 2)
        let stored = try #require(try await harness.stored().first)
        #expect(stored.state == .deadLettered)
        #expect(stored.attemptCount == 2)
    }

    @Test func deadLettersWhenTheNextRetryWouldPassMaxAge() async throws {
        let harness = try Harness(
            transport: MockTransport { _, _ in respond(500) },
            configuration: .init(retryPolicy: Harness.policy(base: 8, maxAge: 10))
        )
        try await harness.outbox.enqueue(try post("/comments"), kind: "createComment")
        await harness.outbox.settle()
        await harness.advance(by: 8)

        // The third attempt would be at 8 + 16 seconds, past the 10-second max age.
        #expect(await harness.transport.sent.count == 2)
        #expect(try await harness.stored().first?.state == .deadLettered)
    }
}

@Suite struct OutboxRelaunchTests {
    @Test func startResumesRequestsSavedByAnEarlierRun() async throws {
        let temp = TemporaryDirectory()
        let store = try FileQueueStore(directory: temp.url)
        let url = try #require(URL(string: "https://api.example.com/comments"))
        let pending = QueuedRequest(sequence: 1, kind: "createComment", method: "POST", url: url)
        let interrupted = QueuedRequest(sequence: 2, kind: "createComment", method: "POST", url: url, state: .inFlight)
        try await store.insert(pending, body: nil)
        try await store.insert(interrupted, body: Data("body".utf8))

        let transport = MockTransport()
        let outbox = Outbox(store: store, transport: transport, networkMonitor: nil, clock: TestClock())
        try await outbox.start()
        await outbox.settle()

        #expect(await transport.sent.count == 2)
        #expect(await transport.sent.last?.body == .data(Data("body".utf8)))
        #expect(try await store.loadAll().isEmpty)
    }

    @Test func newRequestsAreOrderedAfterSavedOnes() async throws {
        let temp = TemporaryDirectory()
        let store = try FileQueueStore(directory: temp.url)
        let url = try #require(URL(string: "https://api.example.com/1"))
        let saved = QueuedRequest(sequence: 41, kind: "edit", lane: "a", method: "POST", url: url, state: .deadLettered)
        try await store.insert(saved, body: nil)

        let outbox = Outbox(
            store: store, transport: MockTransport(gate: Gate()), networkMonitor: nil, clock: TestClock())
        try await outbox.enqueue(try post("/2"), kind: "edit", lane: "a")

        #expect(try await outbox.queuedRequests().map(\.sequence) == [41, 42])
    }
}
