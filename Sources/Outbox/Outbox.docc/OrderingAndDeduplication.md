# Ordering and Deduplication

Keep dependent requests in order, and collapse repeated changes into one request.

## Lanes

Pass a `lane` to ``Outbox/Outbox/enqueue(_:kind:lane:dedupe:metadata:)`` to group requests that
must be sent in order. Requests in a lane are sent one at a time, in the order they were enqueued.
Different lanes run in parallel, up to ``Outbox/Configuration/maxConcurrentRequests``.

```swift
try await outbox.enqueue(createPost, kind: "createPost", lane: "post-\(localID)")
try await outbox.enqueue(editPost, kind: "editPost", lane: "post-\(localID)")
```

A request with no lane is independent and may be sent in parallel with anything else.

When the first request in a lane fails permanently, ``Outbox/Configuration/laneFailurePolicy``
decides what happens:

- ``LaneFailurePolicy/stopLane`` (the default) holds the rest of the lane until you
  ``Outbox/Outbox/retry(_:)`` or ``Outbox/Outbox/cancel(_:)`` the failed request. Use it when later
  requests depend on earlier ones.
- ``LaneFailurePolicy/skip`` moves on to the next request.

A `Retry-After` from the server pauses every request to that host, whatever its lane.

## Deduplication

When only the latest state matters, pass a ``Dedupe`` rule. Toggling a like five times while offline
then sends one request:

```swift
try await outbox.enqueue(
    likeRequest(isLiked: isLiked),
    kind: "like",
    dedupe: .replaceQueued("like-\(postID)")
)
```

- ``Dedupe/replaceQueued(_:)`` removes queued requests with the same key and adds the new one.
- ``Dedupe/keepQueued(_:)`` keeps the queued request and discards the new one.

A request that is already being sent is never replaced; the new one waits behind it. Requests with
a dedupe key and no lane share a lane with the other requests that have the same key, so successive
states always arrive in order.
