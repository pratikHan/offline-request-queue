import Foundation

/// Why a send attempt failed.
public enum SendFailure: Error, Codable, Sendable, Hashable {
    /// The request never got an HTTP response. `code` is a `URLError.Code` raw value.
    case transport(code: Int)

    /// The server answered with a non-2xx status. `retryAfter` is the server's `Retry-After`
    /// delay in seconds, parsed for `429` and `503` responses.
    case http(statusCode: Int, retryAfter: TimeInterval?)

    /// Creates a transport failure from any error thrown by an ``HTTPTransport``.
    public init(_ error: any Error) {
        let code = (error as? URLError)?.code ?? .unknown
        self = .transport(code: code.rawValue)
    }

    /// Whether trying again later might succeed (FR-14).
    ///
    /// - Retryable: transport errors, `408`, `429`, and `5xx`.
    /// - Permanent: other statuses, and transport errors that will fail the same way every time,
    ///   such as a malformed URL, an untrusted certificate, or a missing upload file.
    public var isRetryable: Bool {
        switch self {
        case .transport(let code):
            return !Self.permanentTransportCodes.contains(URLError.Code(rawValue: code))
        case .http(let statusCode, _):
            return statusCode == 408 || statusCode == 429 || (500...599).contains(statusCode)
        }
    }

    private static let permanentTransportCodes: Set<URLError.Code> = [
        .badURL,
        .unsupportedURL,
        .appTransportSecurityRequiresSecureConnection,
        .serverCertificateUntrusted,
        .serverCertificateHasBadDate,
        .serverCertificateNotYetValid,
        .serverCertificateHasUnknownRoot,
        .clientCertificateRejected,
        .clientCertificateRequired,
        .fileDoesNotExist,
        .fileIsDirectory,
        .noPermissionsToReadFile,
        .dataLengthExceedsMaximum,
    ]
}

/// Parses `Retry-After` header values.
enum RetryAfter {
    /// Returns the delay in seconds for a value given as seconds (`"120"`) or as an HTTP date
    /// (`"Wed, 21 Oct 2026 07:28:00 GMT"`). Dates in the past give `0`.
    static func parse(_ value: String, now: Date) -> TimeInterval? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if let seconds = Int(trimmed) {
            return seconds >= 0 ? TimeInterval(seconds) : nil
        }
        guard let date = httpDateFormatter().date(from: trimmed) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }

    private static func httpDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }
}
