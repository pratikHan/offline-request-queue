import Foundation

/// Returns the request to send, usually with credentials added. See ``Outbox/Configuration/adapter``.
public typealias RequestAdapter = @Sendable (URLRequest) async throws -> URLRequest

/// Refreshes the app's credentials after a `401`. See ``Outbox/Configuration/refreshCredentials``.
public typealias CredentialRefresher = @Sendable () async throws -> Void
