import Foundation

/// The on-disk format of one request. Bump `currentSchemaVersion` whenever the format changes.
struct StoredRecord: Codable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var request: QueuedRequest
    var body: StoredBody

    init(request: QueuedRequest, body: StoredBody) {
        self.schemaVersion = Self.currentSchemaVersion
        self.request = request
        self.body = body
    }
}

/// Where a record's body lives.
enum StoredBody: Codable, Sendable, Hashable {
    case none
    case inline(data: Data)
    case file(byteCount: Int)
}

/// Decodes only the schema version, so records from a newer library version can be recognized
/// without decoding the rest of the file.
struct SchemaVersionProbe: Decodable {
    var schemaVersion: Int
}
