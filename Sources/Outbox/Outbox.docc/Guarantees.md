# Guarantees and Non-Guarantees

What the queue promises, and what it needs from your server to deliver effectively-once behavior.

## What Outbox guarantees

- term **Durability**: When ``Outbox/Outbox/enqueue(_:kind:lane:dedupe:metadata:)`` returns, the
  request has been written to disk and flushed. It survives the app being killed, crashing, or the
  device restarting.
- term **At-least-once delivery**: Every request is sent until the server accepts it, the retry
  policy gives up on it, or you cancel it. A request that was in flight when the app died is sent
  again on the next launch.
- term **Stable idempotency key**: Every attempt of a request carries the same key in the
  `Idempotency-Key` header, including attempts after a relaunch.
- term **Order within a lane**: Requests with the same lane are sent one at a time, in the order
  they were enqueued. A request is not sent until the one before it in its lane has succeeded, or
  has been dead-lettered and the lane policy lets the lane continue.
- term **No lost results**: A success is kept on disk, with its response, until the result handler
  for its kind has returned. If the app dies in between, the handler gets the result after the next
  ``Outbox/Outbox/start()``. A dead letter is reported once.
- term **Credentials stay off disk**: `Authorization` and `Cookie` headers are removed before a
  request is saved.

## What Outbox does not guarantee

- term **Exactly-once delivery**: No client can guarantee it alone. If the app dies after the server
  processed a request but before the response arrived, the request is sent again. Combined with a
  server that deduplicates on the idempotency key, the effect is exactly-once.
- term **Order across lanes**: Requests in different lanes, or with no lane, may be sent in parallel
  and arrive in any order.
- term **Delivery while suspended**: iOS suspends apps in the background. Requests are sent while the
  app runs, and during background tasks if you call ``Outbox/Outbox/flush()`` from one. See
  <doc:BackgroundExecution>.
- term **Results for kinds with no handler**: If no handler is registered for a kind, its results
  are only reported through ``Outbox/Outbox/events`` and are not kept.
- term **Conflict resolution**: Outbox sends requests; it does not merge local and server state.

## What your server should do

To turn at-least-once delivery into effectively-once:

1. Read the `Idempotency-Key` header (the name is configurable with
   ``Outbox/Configuration/idempotencyHeaderName``).
2. Store the key with the result of the first request that used it.
3. When the same key arrives again, return the stored result instead of doing the work again.

Return `4xx` only for requests that will never succeed, and `429` or `503` with a `Retry-After`
header when the client should slow down. Other `5xx` statuses and network errors are retried.
