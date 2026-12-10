# Outbox

[![CI](https://github.com/pratikHan/offline-request-queue/actions/workflows/ci.yml/badge.svg)](https://github.com/pratikHan/offline-request-queue/actions/workflows/ci.yml)

A durable offline request queue for Apple platforms.

Requests made while offline, or on a flaky network, are saved to disk and sent when the network
allows. Every retry carries the same `Idempotency-Key`, so a server that honors it never applies a
request twice. Swift 6, actor-based, zero dependencies.

> **Status: 0.x.** The API may still change before 1.0.

## Why

Most apps hand-roll a retry wrapper that loses requests when the app is killed, sends duplicates
after a crash mid-request, replays expired tokens, retries a `400` forever, or blocks the whole
queue behind one bad request. Outbox handles each of those cases.

## Quick start

```swift
import Outbox

// 1. Create one queue at launch.
let outbox = try Outbox()

// 2. Handle results by kind, then start. start() also delivers results saved before a crash.
await outbox.on("createComment") { result in
    switch result.outcome {
    case .success(let response): print("Created", result.request.metadata, response.statusCode)
    case .failure(let failure): print("Gave up:", failure)
    }
}
try await outbox.start()

// 3. Enqueue. This returns once the request is on disk; sending happens in the background.
try await outbox.enqueue(
    request,
    kind: "createComment",
    lane: "post-42",                       // requests in a lane are sent in order
    metadata: ["localID": comment.id.uuidString]
)
```

## Features

- **Durable**: requests are written to disk atomically before `enqueue` returns, and survive the app
  being killed, crashing, or the device restarting.
- **Idempotent retries**: a stable `Idempotency-Key` header on every attempt, including after a
  relaunch.
- **Sensible retries**: exponential backoff with full jitter, `Retry-After` support (which pauses
  the whole host), and dead-lettering of requests that cannot succeed instead of blocking the queue.
- **Ordering**: lanes keep dependent requests in order; independent lanes run in parallel.
- **Deduplication**: `.replaceQueued(key)` sends only the latest state, for example of a like toggle.
- **Connectivity aware**: nothing is sent while offline or on a network your policy disallows, and
  requests are retried as soon as the network comes back.
- **Safe credentials**: `Authorization` and `Cookie` are never stored; an adapter adds fresh tokens
  at send time, and `401` triggers one refresh-and-retry.
- **Results you can't lose**: handlers registered by kind, plus an `AsyncStream` of events for any
  number of observers. A success is kept on disk until its handler has run.
- **Background tasks**: `flush()` sends everything from a `BGAppRefreshTask` and stops promptly when
  the task expires.
- **Testable**: the transport, clock, network monitor, and storage are all protocols.

## Guarantees and non-guarantees

Outbox guarantees **at-least-once delivery with a stable idempotency key** on every request.

No client library can guarantee exactly-once delivery alone: if the app dies after the server
processed a request but before the response arrived, the request is sent again. **Combined with a
server that deduplicates on the `Idempotency-Key` header, the effect is exactly-once.** Your server
should store each key with its first result and return that result when the key is seen again.

| Guaranteed | Not guaranteed |
|---|---|
| A request is on disk once `enqueue` returns | Exactly-once delivery without server support |
| Same idempotency key on every attempt | Order between different lanes |
| Order within a lane | Sending while iOS has the app suspended (use `flush()` in a background task) |
| Results are delivered to handlers even across a crash | Results for kinds with no registered handler (events only) |
| Credentials are never written to disk | Conflict resolution or sync with server state |

See the [Guarantees](Sources/Outbox/Outbox.docc/Guarantees.md) article for details.

## Common tasks

**Add credentials at send time**

```swift
let outbox = try Outbox(configuration: .init(
    adapter: { request in
        var request = request
        request.setValue("Bearer \(try await auth.validAccessToken())", forHTTPHeaderField: "Authorization")
        return request
    },
    refreshCredentials: { try await auth.refresh() }   // called once on 401
))
```

If the adapter or refresh throws (for example, the user signed out), the queue pauses until
`outbox.resume()`. Call `outbox.purge()` when a different user signs in.

**Send only the latest state**

```swift
try await outbox.enqueue(likeRequest(liked), kind: "like", dedupe: .replaceQueued("like-\(postID)"))
```

**Manage failures**

```swift
for request in try await outbox.deadLetters() {
    try await outbox.retry(request.id)   // or outbox.cancel(request.id)
}
```

**Flush from a background task**

```swift
BGTaskScheduler.shared.register(forTaskWithIdentifier: "com.example.outbox", using: nil) { task in
    let flush = Task { task.setTaskCompleted(success: (try? await outbox.flush())?.remaining == 0) }
    task.expirationHandler = { flush.cancel() }
}
```

**Configure retries and networks**

```swift
let outbox = try Outbox(configuration: .init(
    retryPolicy: .exponential(base: 1, max: 300, maxAttempts: 10, maxAge: 3 * 24 * 60 * 60),
    maxConcurrentRequests: 4,
    laneFailurePolicy: .stopLane,
    networkPolicy: NetworkPolicy(allowsExpensive: true, allowsConstrained: false)
))
```

## Documentation

The full documentation, including articles on authentication, ordering, background execution, and
testing, is in the DocC catalog at [`Sources/Outbox/Outbox.docc`](Sources/Outbox/Outbox.docc). In
Xcode, choose **Product › Build Documentation**.

## Demo app

[`Demo/OutboxDemo.swiftpm`](Demo/OutboxDemo.swiftpm) is a SwiftUI app with an in-process fake server
and an airplane-mode switch. Like posts, add comments, toggle airplane mode or server errors, and
watch the queue, events, and dead letters update. Quit and relaunch while offline: the queue is
still there. Open it in Xcode or Swift Playgrounds and run it on an iOS simulator or a Mac.

## Installation

Swift Package Manager:

```swift
dependencies: [
    .package(url: "https://github.com/pratikHan/offline-request-queue.git", from: "0.1.0")
],
targets: [
    .target(name: "YourApp", dependencies: [.product(name: "Outbox", package: "offline-request-queue")])
]
```

Or in Xcode: **File › Add Package Dependencies…** and enter the repository URL.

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

MIT. See [LICENSE](LICENSE).
