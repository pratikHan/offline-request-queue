import Foundation
import Testing

@testable import Outbox

@Suite struct EventTests {
    @Test func successfulRequestEvents() async throws {
        let harness = try Harness()
        let log = EventLog(harness.outbox.events)
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        await harness.outbox.settle()

        #expect(await log.labels(count: 3) == ["enqueued /1", "started /1", "succeeded /1 200"])
    }

    @Test func retriedRequestEvents() async throws {
        let harness = try Harness(transport: MockTransport { _, attempt in respond(attempt == 1 ? 503 : 200) })
        let log = EventLog(harness.outbox.events)
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        await harness.outbox.settle()
        await harness.advance(by: 2)

        #expect(
            await log.labels(count: 5) == ["enqueued /1", "started /1", "failed /1", "started /1", "succeeded /1 200"]
        )
    }

    @Test func deadLetteredRequestEvents() async throws {
        let harness = try Harness(transport: MockTransport { _, _ in respond(422) })
        let log = EventLog(harness.outbox.events)
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        await harness.outbox.settle()

        #expect(await log.labels(count: 3) == ["enqueued /1", "started /1", "deadLettered /1"])
    }

    @Test func everySubscriberGetsEveryEvent() async throws {
        let harness = try Harness()
        let first = EventLog(harness.outbox.events)
        let second = EventLog(harness.outbox.events)
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        await harness.outbox.settle()

        #expect(await first.labels(count: 3) == second.labels(count: 3))
        #expect(first.labels.count == 3)
    }

    @Test func removalsAreReportedAsCancelled() async throws {
        let harness = try Harness()
        let log = EventLog(harness.outbox.events)
        await harness.network(.offline)
        try await harness.outbox.enqueue(try post("/old"), kind: "like", dedupe: .replaceQueued("like"))
        try await harness.outbox.enqueue(try post("/new"), kind: "like", dedupe: .replaceQueued("like"))
        let cancelled = try await harness.outbox.enqueue(try post("/cancelled"), kind: "like")
        try await harness.outbox.enqueue(try post("/purged"), kind: "like")
        try await harness.outbox.cancel(cancelled)
        try await harness.outbox.purge()

        #expect(
            await log.labels(count: 8) == [
                "enqueued /old", "cancelled /old", "enqueued /new", "enqueued /cancelled", "enqueued /purged",
                "cancelled /cancelled", "cancelled /new", "cancelled /purged",
            ]
        )
    }

    @Test func authenticationPauseEvents() async throws {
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
        let log = EventLog(harness.outbox.events)
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        await harness.outbox.settle()
        await signedIn.set(true)
        await harness.outbox.resume()
        await harness.outbox.settle()

        #expect(
            await log.labels(count: 6) == [
                "enqueued /1", "started /1", "paused", "resumed", "started /1", "succeeded /1 200",
            ]
        )
    }
}

@Suite struct ResultHandlerTests {
    @Test func successHandlerGetsTheResponseAndMetadata() async throws {
        let transport = MockTransport { _, _ in HTTPResponse(statusCode: 201, body: Data(#"{"id":7}"#.utf8)) }
        let harness = try Harness(transport: transport)
        let results = Recorder<RequestResult>()
        await harness.outbox.on("createComment") { await results.record($0) }
        try await harness.outbox.start()

        try await harness.outbox.enqueue(try post("/comments"), kind: "createComment", metadata: ["localID": "abc"])
        await harness.outbox.settle()

        let result = try #require(await results.values.first)
        #expect(result.request.metadata == ["localID": "abc"])
        guard case .success(let response) = result.outcome else {
            Issue.record("expected success, got \(result.outcome)")
            return
        }
        #expect(response.statusCode == 201)
        #expect(response.body == Data(#"{"id":7}"#.utf8))
        #expect(await results.values.count == 1)
        #expect(try await harness.stored().isEmpty)
    }

    @Test func successIsOnDiskWhileTheHandlerRuns() async throws {
        let harness = try Harness()
        let seen = Recorder<[QueuedRequest.State]>()
        let store = harness.store
        await harness.outbox.on("like") { _ in
            await seen.record((try? await store.loadAll().map(\.state)) ?? [])
        }
        try await harness.outbox.start()
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        await harness.outbox.settle()

        #expect(await seen.values == [[.succeeded]])
        #expect(try await harness.stored().isEmpty)
    }

    @Test func handlerOnlyGetsItsOwnKind() async throws {
        let harness = try Harness()
        let likes = Recorder<String>()
        await harness.outbox.on("like") { await likes.record($0.request.url.path) }
        try await harness.outbox.start()
        try await harness.outbox.enqueue(try post("/like"), kind: "like")
        try await harness.outbox.enqueue(try post("/comment"), kind: "comment")
        await harness.outbox.settle()

        #expect(await likes.values == ["/like"])
        #expect(try await harness.stored().isEmpty)
    }

    @Test func deadLetterIsReportedOnceEvenAcrossRelaunches() async throws {
        let harness = try Harness(transport: MockTransport { _, _ in respond(400) })
        let results = Recorder<RequestResult>()
        await harness.outbox.on("like") { await results.record($0) }
        try await harness.outbox.start()
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        await harness.outbox.settle()

        let result = try #require(await results.values.first)
        guard case .failure(let failure) = result.outcome else {
            Issue.record("expected failure, got \(result.outcome)")
            return
        }
        #expect(failure == .http(statusCode: 400, retryAfter: nil))
        let stored = try #require(try await harness.stored().first)
        #expect(stored.state == .deadLettered)
        #expect(stored.resultDeliveredAt != nil)

        let relaunched = Outbox(
            store: harness.store, transport: MockTransport(), networkMonitor: nil, clock: TestClock())
        await relaunched.on("like") { await results.record($0) }
        try await relaunched.start()
        await relaunched.settle()
        #expect(await results.values.count == 1)
    }

    @Test func successSavedBeforeACrashIsDeliveredAfterRelaunch() async throws {
        let temp = TemporaryDirectory()
        let store = try FileQueueStore(directory: temp.url)
        let url = try #require(URL(string: "https://api.example.com/comments"))
        // The server accepted the request, then the app died before the handler finished.
        let saved = QueuedRequest(
            sequence: 1,
            kind: "createComment",
            metadata: ["localID": "abc"],
            method: "POST",
            url: url,
            state: .succeeded,
            attemptCount: 1,
            response: HTTPResponse(statusCode: 201, body: Data("created".utf8))
        )
        try await store.insert(saved, body: nil)

        let transport = MockTransport()
        let outbox = Outbox(store: store, transport: transport, networkMonitor: nil, clock: TestClock())
        let results = Recorder<RequestResult>()
        await outbox.on("createComment") { await results.record($0) }
        try await outbox.start()
        await outbox.settle()

        let result = try #require(await results.values.first)
        #expect(result.request.metadata == ["localID": "abc"])
        guard case .success(let response) = result.outcome else {
            Issue.record("expected success, got \(result.outcome)")
            return
        }
        #expect(response.body == Data("created".utf8))
        #expect(await transport.sent.isEmpty, "a delivered result is never sent again")
        #expect(try await store.loadAll().isEmpty)
    }

    @Test func savedResultsWithNoHandlerAreDiscardedAtStart() async throws {
        let temp = TemporaryDirectory()
        let store = try FileQueueStore(directory: temp.url)
        let url = try #require(URL(string: "https://api.example.com/x"))
        let success = QueuedRequest(
            sequence: 1, kind: "old", method: "POST", url: url, state: .succeeded,
            response: HTTPResponse(statusCode: 200))
        let deadLetter = QueuedRequest(
            sequence: 2, kind: "old", method: "POST", url: url, state: .deadLettered,
            lastFailure: .http(statusCode: 400, retryAfter: nil))
        try await store.insert(success, body: nil)
        try await store.insert(deadLetter, body: nil)

        let outbox = Outbox(store: store, transport: MockTransport(), networkMonitor: nil, clock: TestClock())
        try await outbox.start()
        await outbox.settle()

        let remaining = try await store.loadAll()
        #expect(remaining.map(\.id) == [deadLetter.id], "dead letters stay until retried or cancelled")
        #expect(remaining.first?.resultDeliveredAt != nil)
    }

    @Test func withoutAHandlerSuccessesAreRemovedImmediately() async throws {
        let harness = try Harness()
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        await harness.outbox.settle()

        #expect(try await harness.stored().isEmpty)
    }

    @Test func resultsBeforeStartAreDeliveredByStart() async throws {
        let harness = try Harness()
        let results = Recorder<String>()
        await harness.outbox.on("like") { await results.record($0.request.url.path) }
        try await harness.outbox.enqueue(try post("/1"), kind: "like")
        await harness.outbox.settle()
        #expect(await results.values.isEmpty)
        #expect(try await harness.stored().map(\.state) == [.succeeded])

        try await harness.outbox.start()
        await harness.outbox.settle()
        #expect(await results.values == ["/1"])
        #expect(try await harness.stored().isEmpty)
    }

    @Test func slowHandlerDoesNotHoldItsLane() async throws {
        let gate = Gate()
        let harness = try Harness()
        await harness.outbox.on("edit") { _ in await gate.wait() }
        try await harness.outbox.start()
        try await harness.outbox.enqueue(try post("/1"), kind: "edit", lane: "post-1")
        try await harness.outbox.enqueue(try post("/2"), kind: "edit", lane: "post-1")

        #expect(await waitUntil { await harness.transport.sent.count == 2 })
        await gate.open()
        await harness.outbox.settle()
        #expect(try await harness.stored().isEmpty)
    }
}

@Suite struct DeadLetterAPITests {
    @Test func retryingADeadLetterResendsItAndUnblocksItsLane() async throws {
        let transport = MockTransport { request, attempt in
            respond(request.url?.path == "/a1" && attempt == 1 ? 400 : 200)
        }
        let harness = try Harness(transport: transport)
        let failed = try await harness.outbox.enqueue(try post("/a1"), kind: "edit", lane: "a")
        try await harness.outbox.enqueue(try post("/a2"), kind: "edit", lane: "a")
        await harness.outbox.settle()

        #expect(try await harness.outbox.deadLetters().map(\.id) == [failed])
        #expect(try await harness.outbox.pendingCount() == 1)

        try await harness.outbox.retry(failed)
        await harness.outbox.settle()

        #expect(await harness.transport.sentPaths == ["/a1", "/a1", "/a2"])
        #expect(try await harness.outbox.deadLetters().isEmpty)
        #expect(try await harness.outbox.pendingCount() == 0)
        #expect(try await harness.stored().isEmpty)
    }

    @Test func retryingAWaitingRequestSkipsItsBackoff() async throws {
        let transport = MockTransport { _, attempt in respond(attempt == 1 ? 503 : 200) }
        let harness = try Harness(transport: transport, configuration: .init(retryPolicy: Harness.policy(base: 60)))
        let id = try await harness.outbox.enqueue(try post("/1"), kind: "like")
        await harness.outbox.settle()

        try await harness.outbox.retry(id)
        await harness.outbox.settle()
        #expect(await harness.transport.sent.count == 2)
    }

    @Test func cancellingADeadLetterUnblocksItsLane() async throws {
        let transport = MockTransport { request, _ in respond(request.url?.path == "/a1" ? 400 : 200) }
        let harness = try Harness(transport: transport)
        let failed = try await harness.outbox.enqueue(try post("/a1"), kind: "edit", lane: "a")
        try await harness.outbox.enqueue(try post("/a2"), kind: "edit", lane: "a")
        await harness.outbox.settle()

        try await harness.outbox.cancel(failed)
        await harness.outbox.settle()

        #expect(await harness.transport.sentPaths == ["/a1", "/a2"])
        #expect(try await harness.stored().isEmpty)
    }

    @Test func cancelRejectsRequestsThatCannotBeCancelled() async throws {
        let sendGate = Gate()
        let handlerGate = Gate()
        let transport = MockTransport(gate: sendGate)
        let harness = try Harness(transport: transport)
        await harness.outbox.on("like") { _ in await handlerGate.wait() }
        try await harness.outbox.start()
        let id = try await harness.outbox.enqueue(try post("/1"), kind: "like")
        #expect(await waitUntil { await transport.current == 1 })

        await #expect(throws: OutboxError.requestInFlight(id)) { try await harness.outbox.cancel(id) }

        await sendGate.open()
        #expect(await waitUntil { (try? await harness.outbox.queuedRequests().first?.state) == .succeeded })
        await #expect(throws: OutboxError.alreadySucceeded(id)) { try await harness.outbox.cancel(id) }

        let unknown = UUID()
        await #expect(throws: OutboxError.notFound(unknown)) { try await harness.outbox.cancel(unknown) }
        await #expect(throws: OutboxError.notFound(unknown)) { try await harness.outbox.retry(unknown) }

        await handlerGate.open()
        await harness.outbox.settle()
    }

    @Test func purgeRemovesEverythingExceptRequestsInFlight() async throws {
        let gate = Gate()
        let harness = try Harness(
            transport: MockTransport(gate: gate),
            configuration: .init(retryPolicy: Harness.policy(), maxConcurrentRequests: 1)
        )
        for index in 1...3 {
            try await harness.outbox.enqueue(try post("/\(index)"), kind: "like")
        }
        #expect(await waitUntil { await harness.transport.current == 1 })

        #expect(try await harness.outbox.purge() == 2)
        #expect(try await harness.outbox.pendingCount() == 1)

        await gate.open()
        await harness.outbox.settle()
        #expect(await harness.transport.sentPaths == ["/1"])
        #expect(try await harness.stored().isEmpty)
    }
}
