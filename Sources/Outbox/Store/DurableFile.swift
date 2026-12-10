import Foundation

/// File helpers that keep the queue consistent across crashes.
enum DurableFile {
    /// Writes `data` to `destination` so that readers see either the old file or the complete new
    /// one, never a partial write.
    ///
    /// The data goes to a temporary file in `scratchDirectory` (which must be on the same volume),
    /// is flushed to disk, and is then renamed over the destination.
    static func write(_ data: Data, to destination: URL, scratchDirectory: URL) throws {
        let temporary = scratchDirectory.appendingPathComponent(UUID().uuidString)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError.fromErrno() }

        do {
            try applyProtection(toItemAt: temporary)
            try writeAll(data, to: descriptor)
            guard fsync(descriptor) == 0 else { throw POSIXError.fromErrno() }
        } catch {
            close(descriptor)
            unlink(temporary.path)
            throw error
        }
        close(descriptor)

        guard rename(temporary.path, destination.path) == 0 else {
            let error = POSIXError.fromErrno()
            unlink(temporary.path)
            throw error
        }
        syncDirectory(destination.deletingLastPathComponent())
    }

    /// Creates a directory, and any missing parents, with the queue's data protection class.
    static func createDirectory(at url: URL) throws {
        var attributes: [FileAttributeKey: Any] = [:]
        #if !os(macOS)
            attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: attributes
        )
    }

    /// Uses `completeUntilFirstUserAuthentication` so background work can read the queue while
    /// the device is locked. macOS has no per-file data protection, so this does nothing there.
    private static func applyProtection(toItemAt url: URL) throws {
        #if !os(macOS)
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        #endif
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Foundation.write(descriptor, base + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError.fromErrno()
                }
                offset += written
            }
        }
    }

    /// Flushes a directory so a completed rename survives power loss. Best effort: the rename has
    /// already happened, and failing here would wrongly report the write as lost.
    private static func syncDirectory(_ url: URL) {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        fsync(descriptor)
        close(descriptor)
    }
}

extension POSIXError {
    static func fromErrno() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
