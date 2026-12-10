import Foundation

/// The default ``QueueStore``: one JSON file per request, with no dependencies.
///
/// Layout inside ``directory``:
///
/// ```
/// requests/<id>.json   one record per request (metadata plus small inline bodies)
/// bodies/<id>.body     bodies larger than inlineBodyLimit
/// tmp/                 scratch space for atomic writes
/// quarantine/          records that could not be decoded, kept for debugging
/// ```
///
/// Every write goes to `tmp/`, is flushed, and is then renamed into place, so a crash leaves either
/// the old file or the new one. ``loadAll()`` cleans up whatever a crash left behind.
///
/// The directory is excluded from backups, so restoring a backup onto a new device never replays
/// old requests. On iOS, tvOS, watchOS and visionOS, files use the
/// `completeUntilFirstUserAuthentication` protection class.
public actor FileQueueStore: QueueStore {
    /// The directory holding the queue's files.
    public nonisolated let directory: URL

    /// Bodies up to this many bytes are stored inside the request's record. Larger bodies get their
    /// own file, so uploads can stream from disk.
    public nonisolated let inlineBodyLimit: Int

    nonisolated let requestsDirectory: URL
    nonisolated let bodiesDirectory: URL
    nonisolated let scratchDirectory: URL
    nonisolated let quarantineDirectory: URL

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    private let decoder = JSONDecoder()
    private let fileManager = FileManager.default

    /// Opens the store in `directory`, creating it if needed.
    ///
    /// - Parameters:
    ///   - directory: Where to keep the queue. Use ``defaultDirectory(named:)`` unless you need a
    ///     shared App Group container.
    ///   - inlineBodyLimit: Largest body, in bytes, stored inside the request's record.
    public init(directory: URL, inlineBodyLimit: Int = 64 * 1024) throws {
        self.directory = directory
        self.inlineBodyLimit = inlineBodyLimit
        requestsDirectory = directory.appendingPathComponent("requests", isDirectory: true)
        bodiesDirectory = directory.appendingPathComponent("bodies", isDirectory: true)
        scratchDirectory = directory.appendingPathComponent("tmp", isDirectory: true)
        quarantineDirectory = directory.appendingPathComponent("quarantine", isDirectory: true)

        for url in [directory, requestsDirectory, bodiesDirectory, scratchDirectory, quarantineDirectory] {
            try DurableFile.createDirectory(at: url)
        }

        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var root = directory
        try root.setResourceValues(resourceValues)
    }

    /// The recommended location: `Application Support/<bundle ID>/Outbox/<name>`.
    ///
    /// Use a different `name` for each independent queue in the same app.
    public static func defaultDirectory(named name: String = "default") throws -> URL {
        var url = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        if let bundleID = Bundle.main.bundleIdentifier {
            url.appendPathComponent(bundleID, isDirectory: true)
        }
        return url.appendingPathComponent("Outbox", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
    }

    // MARK: - QueueStore

    /// Returns every stored request, ordered by sequence, after cleaning up after any crash.
    ///
    /// - Leftover temporary files from interrupted writes are deleted.
    /// - Records that cannot be decoded, or whose body file is missing, are moved to `quarantine/`.
    /// - Records written by a newer schema version are skipped but left in place.
    /// - Body files with no matching record (a crash between writing the body and the record) are
    ///   deleted.
    ///
    /// Read errors, such as data protection blocking access before first unlock, are thrown rather
    /// than treated as corruption, so nothing is quarantined just because it could not be read yet.
    public func loadAll() throws -> [QueuedRequest] {
        for file in try contents(of: scratchDirectory) {
            try fileManager.removeItem(at: file)
        }

        var requests: [QueuedRequest] = []
        for file in try contents(of: requestsDirectory) where file.pathExtension == "json" {
            let data = try Data(contentsOf: file)
            guard let probe = try? decoder.decode(SchemaVersionProbe.self, from: data) else {
                try quarantine(recordAt: file)
                continue
            }
            if probe.schemaVersion > StoredRecord.currentSchemaVersion {
                continue
            }
            guard let record = try? decoder.decode(StoredRecord.self, from: data) else {
                try quarantine(recordAt: file)
                continue
            }
            if case .file = record.body,
                !fileManager.fileExists(atPath: bodyURL(for: record.request.id).path)
            {
                try quarantine(recordAt: file)
                continue
            }
            requests.append(record.request)
        }

        for file in try contents(of: bodiesDirectory) {
            let name = file.deletingPathExtension().lastPathComponent
            let record = requestsDirectory.appendingPathComponent(name).appendingPathExtension("json")
            if !fileManager.fileExists(atPath: record.path) {
                try fileManager.removeItem(at: file)
            }
        }

        return requests.sorted { ($0.sequence, $0.id.uuidString) < ($1.sequence, $1.id.uuidString) }
    }

    /// Stores a new request. A large body is written before the record, so a crash in between leaves
    /// only an orphaned body file, which the next ``loadAll()`` deletes.
    public func insert(_ request: QueuedRequest, body: Data?) throws {
        let recordURL = recordURL(for: request.id)
        guard !fileManager.fileExists(atPath: recordURL.path) else {
            throw QueueStoreError.duplicateID(request.id)
        }

        let storedBody: StoredBody
        switch body {
        case nil:
            storedBody = .none
        case let body? where body.count <= inlineBodyLimit:
            storedBody = .inline(data: body)
        case let body?:
            try DurableFile.write(body, to: bodyURL(for: request.id), scratchDirectory: scratchDirectory)
            storedBody = .file(byteCount: body.count)
        }

        do {
            try write(StoredRecord(request: request, body: storedBody))
        } catch {
            if case .file = storedBody {
                try? fileManager.removeItem(at: bodyURL(for: request.id))
            }
            throw error
        }
    }

    /// Replaces a stored request's fields, keeping its body.
    public func update(_ request: QueuedRequest) throws {
        var record = try readRecord(id: request.id)
        record.request = request
        try write(record)
    }

    /// Deletes the record first, then the body, so a crash in between leaves only an orphaned body.
    public func remove(id: UUID) throws {
        let recordURL = recordURL(for: id)
        if fileManager.fileExists(atPath: recordURL.path) {
            try fileManager.removeItem(at: recordURL)
        }
        let bodyURL = bodyURL(for: id)
        if fileManager.fileExists(atPath: bodyURL.path) {
            try fileManager.removeItem(at: bodyURL)
        }
    }

    /// Returns the stored body. Large bodies come back as a file URL so they can be streamed.
    public func body(for id: UUID) throws -> RequestBody {
        switch try readRecord(id: id).body {
        case .none:
            return .none
        case .inline(let data):
            return .data(data)
        case .file:
            return .file(bodyURL(for: id))
        }
    }

    // MARK: - Files

    nonisolated func recordURL(for id: UUID) -> URL {
        requestsDirectory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }

    nonisolated func bodyURL(for id: UUID) -> URL {
        bodiesDirectory.appendingPathComponent(id.uuidString).appendingPathExtension("body")
    }

    private func readRecord(id: UUID) throws -> StoredRecord {
        let url = recordURL(for: id)
        guard fileManager.fileExists(atPath: url.path) else {
            throw QueueStoreError.notFound(id)
        }
        return try decoder.decode(StoredRecord.self, from: Data(contentsOf: url))
    }

    private func write(_ record: StoredRecord) throws {
        let data = try encoder.encode(record)
        try DurableFile.write(data, to: recordURL(for: record.request.id), scratchDirectory: scratchDirectory)
    }

    /// Moves an unusable record, and its body if it has one, out of the queue.
    private func quarantine(recordAt url: URL) throws {
        let name = url.deletingPathExtension().lastPathComponent
        let body = bodiesDirectory.appendingPathComponent(name).appendingPathExtension("body")
        for source in [url, body] where fileManager.fileExists(atPath: source.path) {
            let destination = quarantineDirectory.appendingPathComponent(source.lastPathComponent)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: source, to: destination)
        }
    }

    private func contents(of directory: URL) throws -> [URL] {
        try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
    }
}
