import Foundation
import Testing

@testable import Outbox

@Suite struct IdempotencyKeyTests {
    func sentKeys(_ transport: MockTransport, header: String = "Idempotency-Key") async -> [String?] {
        await transport.sent.map { $0.request.value(forHTTPHeaderField: header) }
    }

    @Test func everyAttemptCarriesTheSameKey() async throws {
        let transport = MockTransport { _, attempt in respond(attempt < 3 ? 503 : 200) }
        let harness = try Harness(transport: transport)
        try await harness.outbox.enqueue(try post("/payments"), kind: "pay")
        await harness.outbox.settle()
        let key = try #require(try await harness.stored().first?.idempotencyKey)

        await harness.advance(by: 2)
        await harness.advance(by: 4)

        #expect(await sentKeys(transport) == [key, key, key])
    }

    @Test func keySurvivesARelaunch() async throws {
        let temp = TemporaryDirectory()
        let store = try FileQueueStore(directory: temp.url)
        let offline = MockTransport { _, _ in throw URLError(.notConnectedToInternet) }
        let firstRun = Outbox(store: store, transport: offline, networkMonitor: nil, clock: TestClock())
        try await firstRun.enqueue(try post("/payments"), kind: "pay")
        await firstRun.settle()
        let key = try #require(try await store.loadAll().first?.idempotencyKey)

        // Relaunch after the first run's 2-second backoff has passed.
        let online = MockTransport()
        let later = TestClock(now: Date(timeIntervalSinceReferenceDate: 60))
        let secondRun = Outbox(store: store, transport: online, networkMonitor: nil, clock: later)
        try await secondRun.start()
        await secondRun.settle()

        #expect(await sentKeys(offline) == [key])
        #expect(await sentKeys(online) == [key])
    }

    @Test func requestInterruptedByACrashIsResentWithItsKey() async throws {
        let temp = TemporaryDirectory()
        let store = try FileQueueStore(directory: temp.url)
        let url = try #require(URL(string: "https://api.example.com/payments"))
        let interrupted = QueuedRequest(
            idempotencyKey: "key-from-before-the-crash",
            sequence: 1,
            kind: "pay",
            method: "POST",
            url: url,
            state: .inFlight,
            attemptCount: 1
        )
        try await store.insert(interrupted, body: nil)

        let transport = MockTransport()
        let outbox = Outbox(store: store, transport: transport, networkMonitor: nil, clock: TestClock())
        try await outbox.start()
        await outbox.settle()

        #expect(await sentKeys(transport) == ["key-from-before-the-crash"])
        #expect(try await store.loadAll().isEmpty)
    }

    @Test func eachRequestGetsItsOwnKey() async throws {
        let harness = try Harness()
        for _ in 1...3 {
            try await harness.outbox.enqueue(try post("/likes"), kind: "like")
        }
        await harness.outbox.settle()

        let keys = await sentKeys(harness.transport).compactMap { $0 }
        #expect(keys.count == 3)
        #expect(Set(keys).count == 3)
    }

    @Test func callerSuppliedKeyIsKept() async throws {
        let harness = try Harness()
        var request = try post("/payments")
        request.setValue("order-42", forHTTPHeaderField: "idempotency-key")
        try await harness.outbox.enqueue(request, kind: "pay")
        await harness.outbox.settle()

        let sent = try #require(await harness.transport.sent.first?.request)
        #expect(sent.value(forHTTPHeaderField: "Idempotency-Key") == "order-42")
        #expect(sent.allHTTPHeaderFields?.keys.filter { $0.lowercased() == "idempotency-key" }.count == 1)
    }

    @Test func headerNameIsConfigurable() async throws {
        let harness = try Harness(
            configuration: .init(retryPolicy: Harness.policy(), idempotencyHeaderName: "X-Request-ID")
        )
        try await harness.outbox.enqueue(try post("/payments"), kind: "pay")
        await harness.outbox.settle()

        let key = try #require(await sentKeys(harness.transport, header: "X-Request-ID").first ?? nil)
        #expect(!key.isEmpty)
        #expect(await sentKeys(harness.transport) == [nil])
    }

    @Test func headerCanBeTurnedOff() async throws {
        let harness = try Harness(configuration: .init(retryPolicy: Harness.policy(), idempotencyHeaderName: nil))
        try await harness.outbox.enqueue(try post("/payments"), kind: "pay")
        await harness.outbox.settle()

        #expect(await sentKeys(harness.transport) == [nil])
    }
}

@Suite struct DedupeTests {
    func like(_ value: Bool) throws -> URLRequest {
        try post("/posts/1/like", body: #"{"liked":\#(value)}"#)
    }

    func bodies(_ transport: MockTransport) async -> [String] {
        await transport.sent.map { sent in
            if case .data(let data) = sent.body { String(decoding: data, as: UTF8.self) } else { "" }
        }
    }

    @Test func replaceQueuedSendsOnlyTheLatestState() async throws {
        let harness = try Harness()
        await harness.network(.offline)
        for liked in [true, false, true, false, true] {
            try await harness.outbox.enqueue(try like(liked), kind: "like", dedupe: .replaceQueued("like-1"))
        }
        #expect(try await harness.stored().count == 1)

        await harness.network(.wifi)
        #expect(await bodies(harness.transport) == [#"{"liked":true}"#])
        #expect(try await harness.stored().isEmpty)
    }

    @Test func replacementIsANewRequestWithANewKey() async throws {
        let harness = try Harness()
        await harness.network(.offline)
        let first = try await harness.outbox.enqueue(try like(true), kind: "like", dedupe: .replaceQueued("like-1"))
        let firstKey = try #require(try await harness.stored().first?.idempotencyKey)
        let second = try await harness.outbox.enqueue(try like(false), kind: "like", dedupe: .replaceQueued("like-1"))

        let stored = try #require(try await harness.stored().first)
        #expect(first != second)
        #expect(stored.id == second)
        #expect(stored.dedupeKey == "like-1")
        #expect(stored.idempotencyKey != firstKey)
    }

    @Test func requestInFlightIsNotReplacedAndTheNewOneWaitsBehindIt() async throws {
        let gate = Gate()
        let harness = try Harness(transport: MockTransport(gate: gate))
        try await harness.outbox.enqueue(try like(true), kind: "like", dedupe: .replaceQueued("like-1"))
        #expect(await waitUntil { await harness.transport.current == 1 })

        try await harness.outbox.enqueue(try like(false), kind: "like", dedupe: .replaceQueued("like-1"))
        #expect(try await harness.stored().count == 2)
        #expect(await harness.transport.sent.count == 1, "must wait for the in-flight request")

        await gate.open()
        await harness.outbox.settle()
        #expect(await bodies(harness.transport) == [#"{"liked":true}"#, #"{"liked":false}"#])
        #expect(await harness.transport.maxConcurrent == 1)
    }

    @Test func replaceAlsoClearsADeadLetteredMatch() async throws {
        let transport = MockTransport { _, attempt in respond(attempt == 1 ? 400 : 200) }
        let harness = try Harness(transport: transport)
        try await harness.outbox.enqueue(try like(true), kind: "like", dedupe: .replaceQueued("like-1"))
        await harness.outbox.settle()
        #expect(try await harness.stored().map(\.state) == [.deadLettered])

        try await harness.outbox.enqueue(try like(false), kind: "like", dedupe: .replaceQueued("like-1"))
        await harness.outbox.settle()

        #expect(await harness.transport.sent.count == 2)
        #expect(try await harness.stored().isEmpty)
    }

    @Test func replaceOnlyTouchesTheSameKey() async throws {
        let harness = try Harness()
        await harness.network(.offline)
        try await harness.outbox.enqueue(try like(true), kind: "like", dedupe: .replaceQueued("like-1"))
        try await harness.outbox.enqueue(try post("/posts/2/like"), kind: "like", dedupe: .replaceQueued("like-2"))
        try await harness.outbox.enqueue(try post("/comments"), kind: "comment")
        try await harness.outbox.enqueue(try like(false), kind: "like", dedupe: .replaceQueued("like-1"))

        #expect(try await harness.stored().map(\.url.path) == ["/posts/2/like", "/comments", "/posts/1/like"])
    }

    @Test func keepQueuedDiscardsTheNewRequest() async throws {
        let harness = try Harness()
        await harness.network(.offline)
        let first = try await harness.outbox.enqueue(try like(true), kind: "like", dedupe: .keepQueued("like-1"))
        let second = try await harness.outbox.enqueue(try like(false), kind: "like", dedupe: .keepQueued("like-1"))

        #expect(second == first)
        await harness.network(.wifi)
        #expect(await bodies(harness.transport) == [#"{"liked":true}"#])
    }

    @Test func keepQueuedEnqueuesWhenTheMatchIsAlreadyInFlight() async throws {
        let gate = Gate()
        let harness = try Harness(transport: MockTransport(gate: gate))
        let first = try await harness.outbox.enqueue(try like(true), kind: "like", dedupe: .keepQueued("like-1"))
        #expect(await waitUntil { await harness.transport.current == 1 })

        let second = try await harness.outbox.enqueue(try like(false), kind: "like", dedupe: .keepQueued("like-1"))
        #expect(second != first)

        await gate.open()
        await harness.outbox.settle()
        #expect(await harness.transport.sent.count == 2)
    }

    @Test func failedReplacementKeepsTheOriginal() async throws {
        let temp = TemporaryDirectory()
        let store = FailingStore(try FileQueueStore(directory: temp.url))
        let outbox = Outbox(store: store, transport: MockTransport(), networkMonitor: nil, clock: TestClock())
        await outbox.networkPathChanged(.offline)
        let original = try await outbox.enqueue(try like(true), kind: "like", dedupe: .replaceQueued("like-1"))

        await store.setFailsInserts(true)
        await #expect(throws: FailingStore.InsertFailed.self) {
            try await outbox.enqueue(try like(false), kind: "like", dedupe: .replaceQueued("like-1"))
        }

        #expect(try await outbox.queuedRequests().map(\.id) == [original])
        #expect(try await store.loadAll().map(\.id) == [original])
    }
}
