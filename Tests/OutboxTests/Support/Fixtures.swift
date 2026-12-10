import Foundation
import Testing

@testable import Outbox

/// A fresh directory per test, deleted when the test ends.
final class TemporaryDirectory: Sendable {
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
