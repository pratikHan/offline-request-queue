# Testing

Replace the network, the clock, the network monitor, and the storage to test code that uses Outbox.

## Overview

Every outside dependency of ``Outbox/Outbox`` is a protocol you can replace:

| Dependency | Protocol | Default |
|---|---|---|
| Network | ``HTTPTransport`` | ``URLSessionTransport`` |
| Time | ``OutboxClock`` | ``SystemClock`` |
| Connectivity | ``NetworkMonitor`` | ``SystemNetworkMonitor`` |
| Storage | ``QueueStore`` | ``FileQueueStore`` |

A transport that answers from a script makes tests fast and deterministic:

```swift
struct ScriptedTransport: HTTPTransport {
    func send(_ request: URLRequest, body: RequestBody) async throws -> HTTPResponse {
        HTTPResponse(statusCode: 201, body: Data(#"{"id":1}"#.utf8))
    }
}

let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
let outbox = Outbox(
    store: try FileQueueStore(directory: directory),
    transport: ScriptedTransport(),
    networkMonitor: nil
)
```

Pass `networkMonitor: nil` so tests do not depend on the machine's network. To test backoff
without waiting, implement ``OutboxClock`` with a clock that only moves when the test advances it.
