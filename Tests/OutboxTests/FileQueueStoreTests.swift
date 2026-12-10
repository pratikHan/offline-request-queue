import Foundation
import Testing

@testable import Outbox

/// A fresh directory per test, deleted when the test ends.
final class TemporaryDirectory {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutboxTests-\(UUID().uuidString)", isDirectory: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

func makeRequest(sequence: UInt64, kind: String = "createComment") throws -> QueuedRequest {
    QueuedRequest(
        sequence: sequence,
        kind: kind,
        lane: "post-1",
        metadata: ["localID": "\(sequence)"],
        method: "POST",
        url: try #require(URL(string: "https://example.com/comments")),
        headers: ["Content-Type": "application/json"]
    )
}

func files(in directory: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
}

@Suite struct FileQueueStorePersistenceTests {
    let temp = TemporaryDirectory()

    @Test func requestsSurviveReopeningTheStore() async throws {
        let first = try makeRequest(sequence: 1)
        let second = try makeRequest(sequence: 2)
        do {
            let store = try FileQueueStore(directory: temp.url)
            try await store.insert(first, body: Data("one".utf8))
            try await store.insert(second, body: nil)
        }

        let reopened = try FileQueueStore(directory: temp.url)
        #expect(try await reopened.loadAll() == [first, second])
        #expect(try await reopened.body(for: first.id) == .data(Data("one".utf8)))
        #expect(try await reopened.body(for: second.id) == RequestBody.none)
    }

    @Test func loadAllOrdersBySequenceNotInsertionOrder() async throws {
        let store = try FileQueueStore(directory: temp.url)
        let requests = try [5, 1, 3].map { try makeRequest(sequence: $0) }
        for request in requests {
            try await store.insert(request, body: nil)
        }

        #expect(try await store.loadAll().map(\.sequence) == [1, 3, 5])
    }

    @Test func idempotencyKeySurvivesReopening() async throws {
        let request = try makeRequest(sequence: 1)
        try await FileQueueStore(directory: temp.url).insert(request, body: nil)

        let loaded = try await FileQueueStore(directory: temp.url).loadAll()
        #expect(loaded.first?.idempotencyKey == request.idempotencyKey)
    }

    @Test func largeBodyIsStoredInItsOwnFile() async throws {
        let store = try FileQueueStore(directory: temp.url, inlineBodyLimit: 16)
        let request = try makeRequest(sequence: 1)
        let body = Data(repeating: 0xAB, count: 1024)
        try await store.insert(request, body: body)

        let stored = try await store.body(for: request.id)
        #expect(stored == .file(store.bodyURL(for: request.id)))
        #expect(try Data(contentsOf: store.bodyURL(for: request.id)) == body)

        let record = try Data(contentsOf: store.recordURL(for: request.id))
        #expect(record.count < body.count, "large body must not be inlined in the record")
    }

    @Test func bodyAtTheLimitIsInlined() async throws {
        let store = try FileQueueStore(directory: temp.url, inlineBodyLimit: 16)
        let request = try makeRequest(sequence: 1)
        try await store.insert(request, body: Data(count: 16))

        #expect(try await store.body(for: request.id) == .data(Data(count: 16)))
        #expect(try files(in: store.bodiesDirectory).isEmpty)
    }

    @Test func updateChangesFieldsAndKeepsBody() async throws {
        let store = try FileQueueStore(directory: temp.url, inlineBodyLimit: 4)
        var request = try makeRequest(sequence: 1)
        let body = Data("a large body".utf8)
        try await store.insert(request, body: body)

        request.state = .inFlight
        request.attemptCount = 3
        request.nextAttemptAt = Date(timeIntervalSince1970: 1_000)
        try await store.update(request)

        let reopened = try FileQueueStore(directory: temp.url, inlineBodyLimit: 4)
        #expect(try await reopened.loadAll() == [request])
        #expect(try await reopened.body(for: request.id) == .file(store.bodyURL(for: request.id)))
    }

    @Test func removeDeletesRecordAndBody() async throws {
        let store = try FileQueueStore(directory: temp.url, inlineBodyLimit: 4)
        let request = try makeRequest(sequence: 1)
        try await store.insert(request, body: Data("a large body".utf8))

        try await store.remove(id: request.id)
        try await store.remove(id: request.id)  // removing twice is a no-op

        #expect(try await store.loadAll().isEmpty)
        #expect(try files(in: store.requestsDirectory).isEmpty)
        #expect(try files(in: store.bodiesDirectory).isEmpty)
    }

    @Test func insertingADuplicateIDThrows() async throws {
        let store = try FileQueueStore(directory: temp.url)
        let request = try makeRequest(sequence: 1)
        try await store.insert(request, body: nil)

        await #expect(throws: QueueStoreError.duplicateID(request.id)) {
            try await store.insert(request, body: nil)
        }
    }

    @Test func updatingOrReadingAMissingRequestThrows() async throws {
        let store = try FileQueueStore(directory: temp.url)
        let request = try makeRequest(sequence: 1)

        await #expect(throws: QueueStoreError.notFound(request.id)) {
            try await store.update(request)
        }
        await #expect(throws: QueueStoreError.notFound(request.id)) {
            try await store.body(for: request.id)
        }
    }

    @Test func concurrentInsertsAreAllPersisted() async throws {
        let store = try FileQueueStore(directory: temp.url, inlineBodyLimit: 8)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for sequence in 1...200 {
                group.addTask {
                    try await store.insert(try makeRequest(sequence: UInt64(sequence)), body: Data(count: sequence))
                }
            }
            try await group.waitForAll()
        }

        let loaded = try await FileQueueStore(directory: temp.url, inlineBodyLimit: 8).loadAll()
        #expect(loaded.map(\.sequence) == Array(1...200))
    }

    @Test func recordsAreVersionedAndReadable() async throws {
        let store = try FileQueueStore(directory: temp.url)
        let request = try makeRequest(sequence: 1)
        try await store.insert(request, body: nil)

        let json = try String(contentsOf: store.recordURL(for: request.id), encoding: .utf8)
        #expect(json.hasPrefix(#"{"body":"#))
        #expect(json.contains(#""schemaVersion":1"#))
        #expect(json.contains(request.idempotencyKey))
    }
}

/// Recreates the states a crash can leave on disk, then checks that `loadAll()` recovers.
@Suite struct FileQueueStoreCrashRecoveryTests {
    let temp = TemporaryDirectory()

    @Test func interruptedWriteKeepsThePreviousVersion() async throws {
        let store = try FileQueueStore(directory: temp.url)
        let request = try makeRequest(sequence: 1)
        try await store.insert(request, body: nil)

        // A crash during an update leaves a partial temp file that was never renamed into place.
        let partial = store.scratchDirectory.appendingPathComponent(UUID().uuidString)
        try Data(#"{"body":{"none":{}},"req"#.utf8).write(to: partial)

        let reopened = try FileQueueStore(directory: temp.url)
        #expect(try await reopened.loadAll() == [request])
        #expect(try files(in: store.scratchDirectory).isEmpty)
    }

    @Test func orphanedBodyFromAnInterruptedInsertIsDeleted() async throws {
        let store = try FileQueueStore(directory: temp.url)
        // A crash after the body was written but before its record was.
        let orphan = store.bodyURL(for: UUID())
        try Data("body".utf8).write(to: orphan)

        #expect(try await store.loadAll().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
    }

    @Test func corruptRecordIsQuarantinedAndOthersStillLoad() async throws {
        let store = try FileQueueStore(directory: temp.url, inlineBodyLimit: 4)
        let good = try makeRequest(sequence: 1)
        try await store.insert(good, body: nil)

        let badID = UUID()
        try Data("{not json".utf8).write(to: store.recordURL(for: badID))
        try Data("a large body".utf8).write(to: store.bodyURL(for: badID))

        #expect(try await store.loadAll() == [good])
        #expect(try files(in: store.quarantineDirectory) == ["\(badID).body", "\(badID).json"])
        #expect(try files(in: store.bodiesDirectory).isEmpty)
    }

    @Test func recordWhoseBodyFileIsMissingIsQuarantined() async throws {
        let store = try FileQueueStore(directory: temp.url, inlineBodyLimit: 4)
        let request = try makeRequest(sequence: 1)
        try await store.insert(request, body: Data("a large body".utf8))
        try FileManager.default.removeItem(at: store.bodyURL(for: request.id))

        #expect(try await store.loadAll().isEmpty)
        #expect(try files(in: store.quarantineDirectory) == ["\(request.id).json"])
    }

    @Test func recordFromANewerSchemaIsSkippedButKept() async throws {
        let store = try FileQueueStore(directory: temp.url)
        let future = store.recordURL(for: UUID())
        try Data(#"{"schemaVersion":99,"somethingNew":true}"#.utf8).write(to: future)

        #expect(try await store.loadAll().isEmpty)
        #expect(FileManager.default.fileExists(atPath: future.path))
        #expect(try files(in: store.quarantineDirectory).isEmpty)
    }

    @Test func inFlightStateIsPersistedForRecoveryAtLaunch() async throws {
        let store = try FileQueueStore(directory: temp.url)
        var request = try makeRequest(sequence: 1)
        try await store.insert(request, body: nil)
        request.state = .inFlight
        try await store.update(request)

        // The app dies here. On relaunch the request is still marked in flight, so the queue can
        // tell it was interrupted and retry it with the same idempotency key (step 4).
        let loaded = try await FileQueueStore(directory: temp.url).loadAll()
        #expect(loaded.first?.state == .inFlight)
    }
}

@Suite struct FileQueueStoreDirectoryTests {
    let temp = TemporaryDirectory()

    @Test func directoryIsExcludedFromBackup() throws {
        let store = try FileQueueStore(directory: temp.url)
        let values = try store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
    }

    @Test func defaultDirectoryIsInApplicationSupport() throws {
        let url = try FileQueueStore.defaultDirectory(named: "uploads")
        #expect(url.path.contains("Application Support"))
        #expect(url.pathComponents.suffix(2) == ["Outbox", "uploads"])
    }
}
