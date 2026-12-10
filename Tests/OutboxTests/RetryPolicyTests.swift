import Foundation
import Testing

@testable import Outbox

@Suite struct SendFailureTests {
    @Test(arguments: [408, 429, 500, 502, 503, 504, 599])
    func retryableStatuses(statusCode: Int) {
        #expect(SendFailure.http(statusCode: statusCode, retryAfter: nil).isRetryable)
    }

    @Test(arguments: [300, 400, 401, 403, 404, 409, 410, 422])
    func permanentStatuses(statusCode: Int) {
        #expect(!SendFailure.http(statusCode: statusCode, retryAfter: nil).isRetryable)
    }

    @Test(arguments: [
        URLError.Code.notConnectedToInternet, .timedOut, .networkConnectionLost, .cannotConnectToHost,
        .dnsLookupFailed, .secureConnectionFailed, .cancelled, .unknown,
    ])
    func retryableTransportErrors(code: URLError.Code) {
        #expect(SendFailure(URLError(code)).isRetryable)
    }

    @Test(arguments: [
        URLError.Code.badURL, .unsupportedURL, .serverCertificateUntrusted, .serverCertificateHasBadDate,
        .clientCertificateRejected, .fileDoesNotExist, .appTransportSecurityRequiresSecureConnection,
    ])
    func permanentTransportErrors(code: URLError.Code) {
        #expect(!SendFailure(URLError(code)).isRetryable)
    }

    @Test func nonURLErrorsCountAsUnknownTransportErrors() {
        struct Custom: Error {}
        #expect(SendFailure(Custom()) == .transport(code: URLError.Code.unknown.rawValue))
    }
}

@Suite struct RetryAfterTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func parsesSeconds() {
        #expect(RetryAfter.parse("120", now: now) == 120)
        #expect(RetryAfter.parse(" 0 ", now: now) == 0)
    }

    @Test func parsesHTTPDates() throws {
        let future = now.addingTimeInterval(90)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"

        #expect(RetryAfter.parse(formatter.string(from: future), now: now) == 90)
        #expect(RetryAfter.parse(formatter.string(from: now.addingTimeInterval(-60)), now: now) == 0)
    }

    @Test func rejectsInvalidValues() {
        #expect(RetryAfter.parse("-5", now: now) == nil)
        #expect(RetryAfter.parse("soon", now: now) == nil)
        #expect(RetryAfter.parse("", now: now) == nil)
    }
}

@Suite struct ExponentialBackoffTests {
    let start = Date(timeIntervalSinceReferenceDate: 0)

    func policy(
        base: TimeInterval = 1,
        max: TimeInterval = 300,
        maxAttempts: Int = 10,
        maxAge: TimeInterval = 1_000_000
    ) -> ExponentialBackoff {
        var policy = ExponentialBackoff(baseDelay: base, maxDelay: max, maxAttempts: maxAttempts, maxAge: maxAge)
        policy.random = { $0.upperBound }
        return policy
    }

    func request(attempts: Int) throws -> QueuedRequest {
        var request = try makeRequest(sequence: 1)
        request = QueuedRequest(
            id: request.id,
            sequence: 1,
            enqueuedAt: start,
            kind: request.kind,
            method: request.method,
            url: request.url,
            attemptCount: attempts
        )
        return request
    }

    let serverError = SendFailure.http(statusCode: 500, retryAfter: nil)

    @Test func delayDoublesUpToTheCap() throws {
        let policy = policy(base: 1, max: 5)
        let delays = try (1...5).map {
            policy.decision(for: serverError, request: try request(attempts: $0), now: start)
        }
        #expect(delays == [.retry(after: 1), .retry(after: 2), .retry(after: 4), .retry(after: 5), .retry(after: 5)])
    }

    @Test func jitterIsDrawnFromZeroToTheCap() throws {
        let ranges = Ranges()
        var policy = policy(base: 2, max: 300)
        policy.random = { range in
            ranges.append(range)
            return range.lowerBound
        }

        let decision = policy.decision(for: serverError, request: try request(attempts: 3), now: start)
        #expect(decision == .retry(after: 0))
        #expect(ranges.values == [0...8])
    }

    @Test func retryAfterReplacesBackoffFor429And503Only() throws {
        let policy = policy(base: 1, max: 5)
        let request = try request(attempts: 1)

        let tooMany = SendFailure.http(statusCode: 429, retryAfter: 120)
        let unavailable = SendFailure.http(statusCode: 503, retryAfter: 30)
        let other = SendFailure.http(statusCode: 500, retryAfter: 120)
        #expect(policy.decision(for: tooMany, request: request, now: start) == .retry(after: 120))
        #expect(policy.decision(for: unavailable, request: request, now: start) == .retry(after: 30))
        #expect(policy.decision(for: other, request: request, now: start) == .retry(after: 1))
    }

    @Test func permanentFailuresAreDeadLettered() throws {
        let decision = policy().decision(
            for: .http(statusCode: 400, retryAfter: nil),
            request: try request(attempts: 1),
            now: start
        )
        #expect(decision == .deadLetter)
    }

    @Test func stopsAfterMaxAttempts() throws {
        let policy = policy(maxAttempts: 3)
        #expect(policy.decision(for: serverError, request: try request(attempts: 2), now: start) == .retry(after: 2))
        #expect(policy.decision(for: serverError, request: try request(attempts: 3), now: start) == .deadLetter)
    }

    @Test func stopsWhenTheNextAttemptWouldPassMaxAge() throws {
        let policy = policy(base: 10, max: 10, maxAge: 60)
        let request = try request(attempts: 1)
        #expect(
            policy.decision(for: serverError, request: request, now: start.addingTimeInterval(50)) == .retry(after: 10))
        #expect(policy.decision(for: serverError, request: request, now: start.addingTimeInterval(51)) == .deadLetter)
    }

    @Test func staticFactoryMatchesTheInitializer() {
        let policy: ExponentialBackoff = .exponential(base: 2, max: 60, maxAttempts: 5, maxAge: 3_600)
        #expect(policy.baseDelay == 2)
        #expect(policy.maxDelay == 60)
        #expect(policy.maxAttempts == 5)
        #expect(policy.maxAge == 3_600)
    }
}

/// Collects values from a `@Sendable` closure.
final class Ranges: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ClosedRange<TimeInterval>] = []

    var values: [ClosedRange<TimeInterval>] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ range: ClosedRange<TimeInterval>) {
        lock.lock()
        storage.append(range)
        lock.unlock()
    }
}
