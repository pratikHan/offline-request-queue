import Foundation
import Testing

@testable import Outbox

/// A queue relaunched in the background, with requests saved by an earlier run.
struct BackgroundLaunch {
    let temp = TemporaryDirectory()
    let store: FileQueueStore
    let transport: MockTransport
    let clock = TestClock(now: Date(timeIntervalSinceReferenceDate: 1_000))
    let outbox: Outbox

    init(saved: [QueuedRequest], transport: MockTransport = MockTransport()) async throws {
        store = try FileQueueStore(directory: temp.url)
        for request in saved {
            try await store.insert(request, body: nil)
        }
        self.transport = transport
        outbox = Outbox(
            store: store,
            transport: transport,
            configuration: .init(retryPolicy: Harness.policy()),
            networkMonitor: nil,
            clock: clock
        )
    }
}

func saved(
    _ path: String,
    sequence: UInt64,
    lastFailure: SendFailure? = nil,
    nextAttemptAt: Date? = nil
) throws -> QueuedRequest {
    QueuedRequest(
        sequence: sequence,
        enqueuedAt: Date(timeIntervalSinceReferenceDate: 0),
        kind: "like",
        method: "POST",
        url: try #require(URL(string: "https://api.example.com\(path)")),
        attemptCount: lastFailure == nil ? 0 : 1,
        nextAttemptAt: nextAttemptAt,
        lastFailure: lastFailure
    )
}

@Suite struct FlushTests {
    @Test func sendsEverythingAndReportsTheOutcome() async throws {
        let launch = try await BackgroundLaunch(saved: [
            try saved("/1", sequence: 1), try saved("/2", sequence: 2), try saved("/3", sequence: 3),
        ])

        let result = try await launch.outbox.flush()

        #expect(result == FlushResult(succeeded: 3, failed: 0, deadLettered: 0, remaining: 0))
        #expect(await launch.transport.sentPaths.sorted() == ["/1", "/2", "/3"])
        #expect(try await launch.store.loadAll().isEmpty)
    }

    @Test func countsFailuresAndWhatIsLeft() async throws {
        let transport = MockTransport { request, _ in
            switch request.url?.path {
            case "/unavailable": respond(503)
            case "/invalid": respond(400)
            default: respond(200)
            }
        }
        let launch = try await BackgroundLaunch(
            saved: [
                try saved("/ok", sequence: 1), try saved("/unavailable", sequence: 2),
                try saved("/invalid", sequence: 3),
            ],
            transport: transport
        )

        let result = try await launch.outbox.flush()

        #expect(result == FlushResult(succeeded: 1, failed: 1, deadLettered: 1, remaining: 1))
    }

    @Test func sendsRequestsBackingOffAfterAConnectivityFailure() async throws {
        let offlineBefore = try saved(
            "/1",
            sequence: 1,
            lastFailure: .transport(code: URLError.Code.notConnectedToInternet.rawValue),
            nextAttemptAt: Date(timeIntervalSinceReferenceDate: 1_300)
        )
        let launch = try await BackgroundLaunch(saved: [offlineBefore])

        let result = try await launch.outbox.flush()

        #expect(result.succeeded == 1)
        #expect(result.remaining == 0)
    }

    @Test func leavesRequestsTheServerAskedToDelay() async throws {
        let throttled = try saved(
            "/1",
            sequence: 1,
            lastFailure: .http(statusCode: 503, retryAfter: nil),
            nextAttemptAt: Date(timeIntervalSinceReferenceDate: 1_300)
        )
        let launch = try await BackgroundLaunch(saved: [throttled])

        let result = try await launch.outbox.flush()

        #expect(result == FlushResult(succeeded: 0, failed: 0, deadLettered: 0, remaining: 1))
        #expect(await launch.transport.sent.isEmpty)
    }

    @Test func returnsAtOnceWhenNothingCanBeSent() async throws {
        let launch = try await BackgroundLaunch(saved: [try saved("/1", sequence: 1)])
        await launch.outbox.networkPathChanged(.offline)

        let result = try await launch.outbox.flush()

        #expect(result == FlushResult(succeeded: 0, failed: 0, deadLettered: 0, remaining: 1))
    }

    @Test func deliversSavedResultsBeforeReturning() async throws {
        var success = try saved("/1", sequence: 1)
        success.state = .succeeded
        success.response = HTTPResponse(statusCode: 201)
        let launch = try await BackgroundLaunch(saved: [success])
        let results = Recorder<String>()
        await launch.outbox.on("like") { await results.record($0.request.url.path) }

        try await launch.outbox.flush()

        #expect(await results.values == ["/1"])
        #expect(try await launch.store.loadAll().isEmpty)
    }

    @Test func cancellingStopsWaitingButKeepsWorkSafe() async throws {
        let gate = Gate()
        let launch = try await BackgroundLaunch(
            saved: [try saved("/1", sequence: 1)], transport: MockTransport(gate: gate))
        let outbox = launch.outbox

        let flush = Task { try await outbox.flush() }
        #expect(await waitUntil { await launch.transport.current == 1 })
        flush.cancel()

        await #expect(throws: CancellationError.self) { try await flush.value }
        #expect(try await launch.store.loadAll().map(\.state) == [.inFlight], "relaunch would resend it")

        // If the app keeps running, the request still finishes normally.
        await gate.open()
        await outbox.settle()
        #expect(try await launch.store.loadAll().isEmpty)
    }

    @Test func flushCanBeCalledRepeatedly() async throws {
        let launch = try await BackgroundLaunch(saved: [try saved("/1", sequence: 1)])

        let first = try await launch.outbox.flush()
        let second = try await launch.outbox.flush()

        #expect(first.succeeded == 1)
        #expect(second == FlushResult(succeeded: 0, failed: 0, deadLettered: 0, remaining: 0))
        #expect(await launch.transport.sent.count == 1)
    }
}
