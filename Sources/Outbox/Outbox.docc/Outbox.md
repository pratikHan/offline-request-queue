# ``Outbox``

Durable offline request queuing for Apple platforms.

## Overview

Outbox saves HTTP requests made while offline, or on a flaky network, to disk and sends them
when it can. Requests survive the app being killed, carry a stable idempotency key so retries
never create duplicates on a server that supports one, and are retried with backoff. Failures
that cannot succeed are moved aside instead of blocking the queue.

```swift
let outbox = try Outbox()
await outbox.on("createComment") { result in
    // Update local state with the server's response or the failure.
}
try await outbox.start()

try await outbox.enqueue(request, kind: "createComment", lane: "post-\(postID)")
```

Read <doc:GettingStarted> first, and <doc:Guarantees> before relying on the queue for anything
that must not be lost or duplicated.

## Topics

### Essentials

- <doc:GettingStarted>
- <doc:Guarantees>
- ``Outbox/Outbox``
- ``Outbox/Configuration``

### Ordering and deduplication

- <doc:OrderingAndDeduplication>
- ``LaneFailurePolicy``
- ``Dedupe``

### Results

- ``RequestResult``
- ``ResultHandler``
- ``QueueEvent``
- ``QueuedRequest``

### Retries and failures

- ``RetryPolicy``
- ``ExponentialBackoff``
- ``RetryDecision``
- ``SendFailure``

### Authentication

- <doc:Authentication>
- ``RequestAdapter``
- ``CredentialRefresher``

### Network conditions

- ``NetworkPolicy``
- ``NetworkPath``
- ``NetworkMonitor``
- ``SystemNetworkMonitor``

### Background execution

- <doc:BackgroundExecution>
- ``FlushResult``

### Storage

- ``QueueStore``
- ``FileQueueStore``
- ``RequestBody``
- ``QueueStoreError``

### Customization and testing

- <doc:Testing>
- ``HTTPTransport``
- ``URLSessionTransport``
- ``HTTPResponse``
- ``OutboxClock``
- ``SystemClock``

### Errors

- ``OutboxError``
