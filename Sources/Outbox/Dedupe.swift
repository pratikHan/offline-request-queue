/// How a new request treats queued requests that share its dedupe key (FR-8).
///
/// Use it for actions where only the latest state matters. Toggling "like" five times while offline
/// with `.replaceQueued("like-\(postID)")` sends one request, carrying the final state.
///
/// Only requests that have not started sending are affected. If a matching request is already in
/// flight, the new one waits behind it: requests with a dedupe key and no lane share a lane with
/// the other requests that have the same key, so they are always sent in order.
public enum Dedupe: Sendable, Hashable {
    /// Remove queued requests with this key, including dead-lettered ones, and enqueue the new one.
    /// It joins the end of its lane and gets a new idempotency key, since its body is different.
    case replaceQueued(String)

    /// If a request with this key is waiting to be sent, keep it and discard the new one.
    case keepQueued(String)

    /// The dedupe key.
    public var key: String {
        switch self {
        case .replaceQueued(let key), .keepQueued(let key):
            return key
        }
    }
}
