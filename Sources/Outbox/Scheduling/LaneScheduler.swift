import Foundation

/// What to do when the request at the head of a lane is dead-lettered (FR-18).
public enum LaneFailurePolicy: Sendable, Hashable {
    /// Hold the rest of the lane until the dead-lettered request is retried or cancelled. Safe for
    /// operations that depend on each other, such as create-then-edit.
    case stopLane
    /// Leave the dead-lettered request aside and continue with the next one.
    case skip
}

/// Picks which requests to send next. A pure function, so the ordering rules can be tested
/// without any I/O.
///
/// Rules:
/// - Requests with the same lane are sent one at a time, in `sequence` order (FR-17).
/// - A request with no lane but a dedupe key shares a lane with requests that have the same key,
///   so successive states of the same thing arrive in order.
/// - Any other request with no lane gets a lane of its own.
/// - Lanes run in parallel, up to `maxConcurrent` requests in total, oldest work first.
/// - A lane's head waits until its `nextAttemptAt`, and the rest of the lane waits behind it.
/// - A lane's head also waits while its host is paused by a `Retry-After`.
enum LaneScheduler {
    struct Plan: Equatable {
        /// Requests to start now.
        var start: [QueuedRequest]
        /// When to look again because a waiting lane head becomes due, if any.
        var wakeAt: Date?
    }

    enum LaneKey: Hashable {
        case named(String)
        case dedupe(String)
        case solo(UUID)

        init(_ request: QueuedRequest) {
            if let lane = request.lane {
                self = .named(lane)
            } else if let dedupeKey = request.dedupeKey {
                self = .dedupe(dedupeKey)
            } else {
                self = .solo(request.id)
            }
        }
    }

    /// - Parameters:
    ///   - requests: Every request the queue holds, in any order.
    ///   - blocked: Requests that are not ready to send yet (still being written to disk). They
    ///     hold their lane like a request in flight.
    ///   - pausedHosts: Hosts that asked the client to wait, keyed by ``hostKey(for:)``, with the
    ///     time each pause ends.
    static func plan(
        requests: some Collection<QueuedRequest>,
        blocked: Set<UUID>,
        pausedHosts: [String: Date] = [:],
        now: Date,
        maxConcurrent: Int,
        laneFailurePolicy: LaneFailurePolicy
    ) -> Plan {
        // Succeeded requests only wait for their result handler; they no longer hold their lane.
        let lanes = Dictionary(grouping: requests.filter { $0.state != .succeeded }, by: LaneKey.init)
            .mapValues { $0.sorted { $0.sequence < $1.sequence } }
        var running = requests.filter { $0.state == .inFlight }.count
        var plan = Plan(start: [], wakeAt: nil)

        let heads = lanes.values
            .compactMap { head(of: $0, policy: laneFailurePolicy) }
            .sorted { $0.sequence < $1.sequence }

        for head in heads where head.state == .pending && !blocked.contains(head.id) {
            let pauseEnd = pausedHosts[hostKey(for: head.url)]
            if let due = [head.nextAttemptAt, pauseEnd].compactMap({ $0 }).max(), due > now {
                plan.wakeAt = min(plan.wakeAt ?? due, due)
                continue
            }
            guard running < maxConcurrent else { break }
            plan.start.append(head)
            running += 1
        }
        return plan
    }

    /// Groups URLs by server for host-wide pauses.
    static func hostKey(for url: URL) -> String {
        (url.host ?? "").lowercased()
    }

    /// The request that decides what the lane does next, or `nil` if the lane is stopped.
    private static func head(of lane: [QueuedRequest], policy: LaneFailurePolicy) -> QueuedRequest? {
        switch policy {
        case .stopLane:
            return lane.first.flatMap { $0.state == .deadLettered ? nil : $0 }
        case .skip:
            return lane.first { $0.state != .deadLettered }
        }
    }
}
