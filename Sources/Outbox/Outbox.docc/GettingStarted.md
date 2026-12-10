# Getting Started

Create a queue at launch, register result handlers, and enqueue requests.

## Create the queue once

Create one ``Outbox/Outbox`` when the app launches and keep it for the app's lifetime. The default
initializer stores the queue in Application Support, excluded from backups.

```swift
let outbox = try Outbox(configuration: .init(
    retryPolicy: .exponential(base: 1, max: 300, maxAttempts: 10),
    networkPolicy: NetworkPolicy(allowsConstrained: false)
))
```

## Register handlers, then start

Results are delivered to the handler registered for each request's `kind`. A success is kept on
disk until its handler returns, so register handlers before calling ``Outbox/Outbox/start()``:
`start()` delivers results saved by an earlier run, then resumes sending.

```swift
await outbox.on("createComment") { result in
    guard let localID = result.request.metadata["localID"] else { return }
    switch result.outcome {
    case .success(let response):
        await comments.markSent(localID, serverResponse: response.body)
    case .failure(let failure):
        await comments.markFailed(localID, reason: failure)
    }
}
try await outbox.start()
```

## Enqueue requests

``Outbox/Outbox/enqueue(_:kind:lane:dedupe:metadata:)`` returns once the request is on disk.
Sending happens in the background.

```swift
var request = URLRequest(url: URL(string: "https://api.example.com/posts/42/comments")!)
request.httpMethod = "POST"
request.setValue("application/json", forHTTPHeaderField: "Content-Type")
request.httpBody = try JSONEncoder().encode(newComment)

try await outbox.enqueue(
    request,
    kind: "createComment",
    lane: "post-42",
    metadata: ["localID": newComment.id.uuidString]
)
```

Use `metadata` to find the local object a result belongs to. Use a `lane` when requests depend on
each other, such as creating a comment and then editing it. See <doc:OrderingAndDeduplication>.

## Add credentials at send time

Do not put access tokens on the request you enqueue: they would be stored on disk and could be
expired by the time the request is sent. `Authorization` and `Cookie` headers are stripped before
saving. Add credentials in the ``Outbox/Configuration/adapter`` instead. See <doc:Authentication>.

## Watch the queue

``Outbox/Outbox/events`` reports everything that happens, which is useful for a sync indicator or
logging. Each access returns a new stream, so any number of observers can listen.

```swift
for await event in outbox.events {
    if case .deadLettered(let request, let failure) = event {
        logger.error("Gave up on \(request.kind): \(String(describing: failure))")
    }
}
```

Use ``Outbox/Outbox/deadLetters()``, ``Outbox/Outbox/retry(_:)``, ``Outbox/Outbox/cancel(_:)`` and
``Outbox/Outbox/purge()`` to manage requests, for example to offer "Try again" in the UI or to clear
the queue when the user signs out.
