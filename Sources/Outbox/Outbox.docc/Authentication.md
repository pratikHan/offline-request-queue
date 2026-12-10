# Authentication

Add credentials when a request is sent, and recover from expired tokens.

## Add credentials at send time

A queued request can wait for days, so a token added at enqueue time may have expired by the time
it is sent. It would also be written to disk. Instead, set an ``Outbox/Configuration/adapter``,
which runs before every attempt:

```swift
let outbox = try Outbox(configuration: .init(
    adapter: { request in
        var request = request
        request.setValue("Bearer \(try await auth.validAccessToken())", forHTTPHeaderField: "Authorization")
        return request
    },
    refreshCredentials: { try await auth.refresh() }
))
```

`Authorization` and `Cookie` headers on enqueued requests are removed before saving. Change the list
with ``Outbox/Configuration/strippedHeaders``.

## Expired tokens

When a request gets `401 Unauthorized`, Outbox calls ``Outbox/Configuration/refreshCredentials`` and
sends the request once more. If several requests get `401` at the same time, they share a single
refresh. If the request gets `401` again after a successful refresh, it is dead-lettered.

Without a refresh handler, `401` is treated as a permanent failure.

## Signed out

If the adapter or the refresh handler throws, for example because the user signed out, Outbox stops
sending and reports ``QueueEvent/pausedForAuthentication``. No attempts are used up while paused.
When the user signs in again, call ``Outbox/Outbox/resume()``. If the user signs in as someone else,
call ``Outbox/Outbox/purge()`` first so their requests are not sent with the new account.
