# Outbox

[![CI](https://github.com/pratikHan/offline-request-queue/actions/workflows/ci.yml/badge.svg)](https://github.com/pratikHan/offline-request-queue/actions/workflows/ci.yml)

A Swift package for durable offline request queuing on Apple platforms.

> 🚧 **Work in progress** — not ready for production use yet.

Requests made while offline are saved to disk and retried with backoff once the connection returns.
Idempotency keys keep retries from creating duplicates on the server.

## Planned features

- Persists queued requests to disk, so they survive app termination and crashes
- Sends an `Idempotency-Key` header that stays the same across every retry
- Exponential backoff with jitter, `Retry-After` support, and dead-lettering of permanent failures
- Ordered lanes (FIFO per key), with parallel execution across lanes
- Injects auth tokens at send time, so tokens are never stored on disk
- Results delivered through `AsyncStream` events and handlers registered by request kind
- Swift 6 concurrency, zero dependencies

## Installation

Coming soon (Swift Package Manager).

## Requirements

iOS 15+, macOS 12+, tvOS 15+, watchOS 8+, visionOS 1+ · Swift 6

## Development

```sh
swift build
swift test
swift format lint --strict --recursive Package.swift Sources Tests   # lint
swift format --in-place --recursive Package.swift Sources Tests      # auto-format
```

## License

MIT
