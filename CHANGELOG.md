# Changelog

All notable changes to this project are documented here. The project follows
[Semantic Versioning](https://semver.org); before 1.0, minor versions may include breaking changes.

## [0.1.0] - Unreleased

First release.

### Added

- `Outbox` actor: durable `enqueue`, `start()`, and `flush()` for background tasks.
- `FileQueueStore`: one JSON record per request, atomic and flushed writes, large bodies in separate
  files, crash cleanup on load, versioned records, data protection, excluded from backups.
- Stable `Idempotency-Key` header on every attempt, including after relaunch; caller-supplied keys
  are kept.
- Lanes for ordered delivery, parallel across lanes, with `stopLane` or `skip` after a dead letter.
- `Dedupe.replaceQueued` and `Dedupe.keepQueued`.
- `RetryPolicy` with `ExponentialBackoff` (full jitter, cap, max attempts, max age) and failure
  classification; `Retry-After` on `429`/`503` pauses the whole host.
- Connectivity awareness through `NetworkMonitor`, and `NetworkPolicy` for cellular, expensive, and
  Low Data Mode networks.
- Send-time `adapter` for credentials, `Authorization`/`Cookie` stripping before persisting, and a
  `401` refresh-and-retry-once flow that pauses the queue if credentials are unavailable.
- `events` stream, result handlers by kind with crash-safe delivery, and `deadLetters()`,
  `retry(_:)`, `cancel(_:)`, `purge()`, `pendingCount()`.
- DocC documentation and a SwiftUI demo app.
