import Foundation
import Testing

@testable import Outbox

@Suite struct LaneSchedulerTests {
    let now = Date(timeIntervalSinceReferenceDate: 1_000)

    func request(
        _ sequence: UInt64,
        lane: String?,
        state: QueuedRequest.State = .pending,
        dueIn: TimeInterval? = nil
    ) -> QueuedRequest {
        QueuedRequest(
            sequence: sequence,
            kind: "test",
            lane: lane,
            method: "POST",
            url: URL(fileURLWithPath: "/\(sequence)"),
            state: state,
            nextAttemptAt: dueIn.map { now.addingTimeInterval($0) }
        )
    }

    func plan(
        _ requests: [QueuedRequest],
        blocked: Set<UUID> = [],
        maxConcurrent: Int = 10,
        policy: LaneFailurePolicy = .stopLane
    ) -> LaneScheduler.Plan {
        LaneScheduler.plan(
            requests: requests.shuffled(),
            blocked: blocked,
            now: now,
            maxConcurrent: maxConcurrent,
            laneFailurePolicy: policy
        )
    }

    @Test func startsOnlyTheHeadOfEachLane() {
        let requests = [request(1, lane: "a"), request(2, lane: "a"), request(3, lane: "b"), request(4, lane: "b")]
        #expect(plan(requests).start.map(\.sequence) == [1, 3])
    }

    @Test func requestsWithoutALaneEachGetTheirOwn() {
        let requests = [request(1, lane: nil), request(2, lane: nil), request(3, lane: nil)]
        #expect(plan(requests).start.map(\.sequence) == [1, 2, 3])
    }

    @Test func respectsTheConcurrencyLimitOldestFirst() {
        let requests = (1...5).map { request(UInt64($0), lane: nil) } + [request(6, lane: nil, state: .inFlight)]
        #expect(plan(requests, maxConcurrent: 3).start.map(\.sequence) == [1, 2])
    }

    @Test func laneWithARequestInFlightWaits() {
        let requests = [request(1, lane: "a", state: .inFlight), request(2, lane: "a"), request(3, lane: "b")]
        #expect(plan(requests).start.map(\.sequence) == [3])
    }

    @Test func headWaitingForItsRetryTimeHoldsTheLaneAndSetsTheWakeTime() {
        let requests = [
            request(1, lane: "a", dueIn: 30), request(2, lane: "a"),
            request(3, lane: "b", dueIn: 10),
            request(4, lane: "c", dueIn: -5),
        ]
        let plan = plan(requests)
        #expect(plan.start.map(\.sequence) == [4])
        #expect(plan.wakeAt == now.addingTimeInterval(10))
    }

    @Test func blockedHeadHoldsItsLane() {
        let first = request(1, lane: "a")
        let requests = [first, request(2, lane: "a"), request(3, lane: "b")]
        #expect(plan(requests, blocked: [first.id]).start.map(\.sequence) == [3])
    }

    @Test func deadLetteredHeadStopsTheLaneByDefault() {
        let requests = [request(1, lane: "a", state: .deadLettered), request(2, lane: "a"), request(3, lane: "b")]
        #expect(plan(requests, policy: .stopLane).start.map(\.sequence) == [3])
    }

    @Test func skipPolicyContinuesPastDeadLetters() {
        let requests = [request(1, lane: "a", state: .deadLettered), request(2, lane: "a"), request(3, lane: "b")]
        #expect(plan(requests, policy: .skip).start.map(\.sequence) == [2, 3])
    }

    @Test func nothingToDoGivesAnEmptyPlan() {
        #expect(plan([]) == LaneScheduler.Plan(start: [], wakeAt: nil))
    }
}
