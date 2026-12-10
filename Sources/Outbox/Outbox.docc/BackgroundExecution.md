# Background Execution

Send queued requests from a background task.

## Overview

iOS suspends apps shortly after they move to the background, which pauses the queue. To send
requests while the app is not in use, schedule a `BGAppRefreshTask` or `BGProcessingTask` and call
``Outbox/Outbox/flush()`` from it.

`flush()` loads the queue, delivers saved results, sends everything that is due, and returns a
``FlushResult`` once nothing is left in flight. Requests backing off after a network error are sent
at once, since a background launch usually means the network is available. Requests the server
asked to delay keep waiting.

```swift
import BackgroundTasks

BGTaskScheduler.shared.register(forTaskWithIdentifier: "com.example.outbox", using: nil) { task in
    let flush = Task {
        do {
            let result = try await outbox.flush()
            task.setTaskCompleted(success: result.remaining == 0)
        } catch {
            task.setTaskCompleted(success: false)
        }
        scheduleOutboxRefresh()
    }
    task.expirationHandler = { flush.cancel() }
}
```

When the system ends the task, cancelling `flush()` makes it return at once. A request that was in
flight stays recorded as in flight, so if the app is suspended before the response arrives, the
request is sent again on the next launch with the same idempotency key.

Schedule the next refresh when there is still work to do:

```swift
func scheduleOutboxRefresh() {
    let request = BGAppRefreshTaskRequest(identifier: "com.example.outbox")
    request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
    try? BGTaskScheduler.shared.submit(request)
}
```
