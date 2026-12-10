import Foundation

/// A durable queue of HTTP requests that are sent, in order per lane, once they can be.
///
/// Requests are written to disk before ``enqueue(_:kind:lane:dedupe:metadata:)`` returns, so they survive
/// the app being killed. Failed sends are retried according to the ``Configuration/retryPolicy``;
/// permanent failures are dead-lettered.
public actor Outbox {
    /// Settings for an ``Outbox``.
    public struct Configuration: Sendable {
        /// Decides whether and when failed requests are retried.
        public var retryPolicy: any RetryPolicy

        /// Most requests sent at the same time, across all lanes.
        public var maxConcurrentRequests: Int

        /// What happens to a lane when its first request is dead-lettered.
        public var laneFailurePolicy: LaneFailurePolicy

        /// Which kinds of network requests may be sent over.
        public var networkPolicy: NetworkPolicy

        /// Header that carries each request's idempotency key, or `nil` to not send one (FR-6).
        public var idempotencyHeaderName: String?

        /// Headers removed before a request is written to disk, matched case-insensitively (FR-20).
        /// Credentials should be added at send time by ``adapter`` instead.
        public var strippedHeaders: Set<String>

        /// Runs just before every send attempt, including retries, and returns the request to send.
        /// Use it to add a fresh access token (FR-19).
        ///
        /// If it throws, the attempt is not made and the queue pauses until ``Outbox/resume()``.
        public var adapter: RequestAdapter?

        /// Called when a request gets `401 Unauthorized`. Refresh the credentials the ``adapter``
        /// adds, then return; the request is sent once more with the new credentials.
        ///
        /// If it throws, for example because the user signed out, the queue pauses until
        /// ``Outbox/resume()``. Concurrent `401`s share one call. Without a handler, `401` is
        /// treated as a permanent failure.
        public var refreshCredentials: CredentialRefresher?

        /// Creates a configuration.
        public init(
            retryPolicy: any RetryPolicy = .exponential(),
            maxConcurrentRequests: Int = 4,
            laneFailurePolicy: LaneFailurePolicy = .stopLane,
            networkPolicy: NetworkPolicy = NetworkPolicy(),
            idempotencyHeaderName: String? = "Idempotency-Key",
            strippedHeaders: Set<String> = ["Authorization", "Cookie"],
            adapter: RequestAdapter? = nil,
            refreshCredentials: CredentialRefresher? = nil
        ) {
            self.retryPolicy = retryPolicy
            self.maxConcurrentRequests = maxConcurrentRequests
            self.laneFailurePolicy = laneFailurePolicy
            self.networkPolicy = networkPolicy
            self.idempotencyHeaderName = idempotencyHeaderName
            self.strippedHeaders = strippedHeaders
            self.adapter = adapter
            self.refreshCredentials = refreshCredentials
        }
    }

    /// The configuration the queue was created with.
    public nonisolated let configuration: Configuration

    private let store: any QueueStore
    private let transport: any HTTPTransport
    private let clock: any OutboxClock
    private let networkMonitor: (any NetworkMonitor)?

    /// Every stored request that has not succeeded or been removed, by ID.
    private var requests: [UUID: QueuedRequest] = [:]
    /// Requests added to `requests` whose store insert has not finished. They hold their lane so
    /// a later request in the same lane cannot overtake them.
    private var unpersisted: Set<UUID> = []
    private var nextSequence: UInt64 = 1
    private var loadTask: Task<Void, any Error>?
    private var isLoaded = false
    private var wakeTask: Task<Void, Never>?
    private var wakeAt: Date?
    private var idleWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    /// Outcomes so far, so ``flush()`` can report what happened while it ran.
    private var outcomeCounts = FlushResult(succeeded: 0, failed: 0, deadLettered: 0, remaining: 0)
    /// The latest path from the network monitor, or `nil` before the first report.
    private(set) var networkPath: NetworkPath?
    private var monitorTask: Task<Void, Never>?
    /// Hosts that answered with `Retry-After`, and when each may be contacted again.
    private var pausedHosts: [String: Date] = [:]
    /// Whether sending is paused until the app supplies credentials and calls ``resume()``.
    public private(set) var isPausedForAuthentication = false
    /// Counts successful credential refreshes. A `401` for a request sent before the latest
    /// refresh is retried without refreshing again.
    private var credentialGeneration = 0
    private var refreshTask: Task<Void, any Error>?
    /// Requests already resent once after a `401`. Another `401` for them is a real failure.
    private var retriedAfterUnauthorized: Set<UUID> = []
    private let broadcaster = EventBroadcaster()
    private var handlers: [String: ResultHandler] = [:]
    /// Requests whose result handler is running.
    private var delivering: Set<UUID> = []
    /// Set by ``start()``. Results saved by earlier runs are delivered from then on.
    private var isStarted = false

    /// Delay before retrying a request whose state could not be written to disk.
    private static let storeFailureRetryDelay: TimeInterval = 5

    /// Creates a queue backed by `store`.
    ///
    /// Call ``start()`` at launch to resume requests left over from previous runs.
    ///
    /// - Parameters:
    ///   - store: Where requests are saved.
    ///   - transport: Sends requests over the network.
    ///   - configuration: Retry, ordering, network, and authentication settings.
    ///   - networkMonitor: Reports connectivity changes. Pass `nil` to ignore connectivity and rely
    ///     on the retry policy alone.
    ///   - clock: The time source for backoff and expiry.
    public init(
        store: any QueueStore,
        transport: any HTTPTransport = URLSessionTransport(),
        configuration: Configuration = Configuration(),
        networkMonitor: (any NetworkMonitor)? = SystemNetworkMonitor(),
        clock: any OutboxClock = SystemClock()
    ) {
        self.store = store
        self.transport = transport
        self.configuration = configuration
        self.networkMonitor = networkMonitor
        self.clock = clock
    }

    deinit {
        monitorTask?.cancel()
        wakeTask?.cancel()
    }

    /// Creates a queue stored in ``FileQueueStore/defaultDirectory(named:)``.
    public init(named name: String = "default", configuration: Configuration = Configuration()) throws {
        let store = try FileQueueStore(directory: FileQueueStore.defaultDirectory(named: name))
        self.init(store: store, configuration: configuration)
    }

    // MARK: - Public API

    /// Loads requests saved by earlier runs, delivers their saved results, and starts sending.
    ///
    /// Register result handlers with ``on(_:perform:)`` first: results saved by an earlier run are
    /// delivered here, and results for kinds with no handler are discarded. Requests that were in
    /// flight when the app last stopped are sent again (FR-9).
    public func start() async throws {
        try await ensureLoaded()
        isStarted = true
        await deliverSavedResults()
        pump()
    }

    /// Everything that happens in the queue, from now on (FR-21).
    ///
    /// Each access returns a new stream, so any number of observers can listen at once. Events
    /// are buffered until read, so keep iterating or cancel the task that reads the stream.
    public nonisolated var events: AsyncStream<QueueEvent> {
        broadcaster.stream()
    }

    /// Registers the handler for results of requests of `kind`, replacing any earlier one (FR-22).
    ///
    /// The handler is called once per request, when it succeeds or is dead-lettered. A success is
    /// saved to disk until the handler returns, so if the app is killed first, the handler gets
    /// the result after the next launch's ``start()``. Register handlers before calling ``start()``.
    public func on(_ kind: String, perform handler: @escaping ResultHandler) {
        handlers[kind] = handler
    }

    /// Saves a request to disk and queues it for sending.
    ///
    /// Returns once the request is durably stored. Sending happens in the background.
    ///
    /// Every attempt carries the same idempotency key in the
    /// ``Configuration/idempotencyHeaderName`` header, including retries after a relaunch. If
    /// `request` already sets that header, its value is used as the key.
    ///
    /// - Parameters:
    ///   - request: The request to send. Its URL, method, headers and `httpBody` are saved.
    ///   - kind: Category used to route the result to a handler, for example `"createComment"`.
    ///   - lane: Requests with the same lane are sent one at a time, in order. Pass `nil` for a
    ///     request that does not need ordering.
    ///   - dedupe: How to treat queued requests with the same dedupe key. See ``Dedupe``.
    ///   - metadata: Values used to match the result back to app state.
    /// - Returns: The queued request's ID. With ``Dedupe/keepQueued(_:)``, this is the existing
    ///   request's ID when the new one was discarded.
    @discardableResult
    public func enqueue(
        _ request: URLRequest,
        kind: String,
        lane: String? = nil,
        dedupe: Dedupe? = nil,
        metadata: [String: String] = [:]
    ) async throws -> UUID {
        guard let url = request.url else { throw OutboxError.missingURL }
        guard request.httpBodyStream == nil else { throw OutboxError.bodyStreamNotSupported }
        try await ensureLoaded()

        // Waiting requests with the same dedupe key. In-flight requests and requests still being
        // written are left alone; the new request queues behind them.
        var matches: [QueuedRequest] = []
        if let key = dedupe?.key {
            matches = requests.values
                .filter { $0.dedupeKey == key && $0.isWaiting && !unpersisted.contains($0.id) }
                .sorted { $0.sequence < $1.sequence }
        }
        if case .keepQueued = dedupe, let existing = matches.first(where: { $0.state == .pending }) {
            return existing.id
        }
        var replaced: [QueuedRequest] = []
        if case .replaceQueued = dedupe {
            replaced = matches
        }

        let callerKey = configuration.idempotencyHeaderName.flatMap { request.value(forHTTPHeaderField: $0) }
        let queued = QueuedRequest(
            idempotencyKey: callerKey ?? UUID().uuidString,
            sequence: nextSequence,
            enqueuedAt: clock.now,
            kind: kind,
            lane: lane,
            dedupeKey: dedupe?.key,
            metadata: metadata,
            method: request.httpMethod ?? "GET",
            url: url,
            headers: persistableHeaders(of: request)
        )
        nextSequence += 1
        requests[queued.id] = queued
        unpersisted.insert(queued.id)
        // Drop replaced requests from memory now so they cannot start sending meanwhile.
        for old in replaced {
            requests[old.id] = nil
        }

        do {
            try await store.insert(queued, body: request.httpBody)
        } catch {
            requests[queued.id] = nil
            unpersisted.remove(queued.id)
            for old in replaced {
                requests[old.id] = old
            }
            pump()
            throw error
        }
        // Remove replaced requests only after the new one is stored, so a crash in between leaves
        // both (sent in order, so the newer state still wins) rather than neither.
        for old in replaced {
            try? await store.remove(id: old.id)
            broadcaster.yield(.cancelled(old))
        }
        unpersisted.remove(queued.id)
        broadcaster.yield(.enqueued(queued))
        pump()
        return queued.id
    }

    /// Resumes sending after a pause for authentication, for example once the user signs in again.
    public func resume() {
        if isPausedForAuthentication {
            isPausedForAuthentication = false
            broadcaster.yield(.resumed)
        }
        pump()
    }

    // MARK: - Inspecting and managing requests (FR-24)

    /// Every request in the queue, oldest first: waiting, in flight, dead-lettered, and succeeded
    /// ones whose result handler has not finished.
    public func queuedRequests() async throws -> [QueuedRequest] {
        try await ensureLoaded()
        return requests.values.sorted { $0.sequence < $1.sequence }
    }

    /// Requests that failed permanently or ran out of retries, oldest first.
    public func deadLetters() async throws -> [QueuedRequest] {
        try await queuedRequests().filter { $0.state == .deadLettered }
    }

    /// The number of requests still to be sent: waiting or in flight.
    public func pendingCount() async throws -> Int {
        try await queuedRequests().filter { $0.state == .pending || $0.state == .inFlight }.count
    }

    /// Sends a request again.
    ///
    /// A dead-lettered request goes back into its lane with a fresh attempt budget, which also
    /// unblocks a lane stopped by it. A waiting request skips the rest of its backoff. Requests in
    /// flight or already succeeded are left alone.
    ///
    /// - Throws: ``OutboxError/notFound(_:)`` if no request has this ID.
    public func retry(_ id: UUID) async throws {
        try await ensureLoaded()
        guard let original = requests[id], !unpersisted.contains(id) else { throw OutboxError.notFound(id) }
        var retried = original
        switch original.state {
        case .inFlight, .succeeded:
            return
        case .pending:
            retried.nextAttemptAt = nil
        case .deadLettered:
            retried.state = .pending
            retried.nextAttemptAt = nil
            retried.attemptCount = 0
            retried.resultDeliveredAt = nil
        }
        try await store.update(retried)
        // Apply only if nothing else changed the request while it was being written.
        guard requests[id] == original else { return }
        requests[id] = retried
        pump()
    }

    /// Removes a waiting or dead-lettered request without sending it.
    ///
    /// - Throws: ``OutboxError/notFound(_:)`` if no request has this ID,
    ///   ``OutboxError/requestInFlight(_:)`` if it is being sent, and
    ///   ``OutboxError/alreadySucceeded(_:)`` if it has already been accepted by the server.
    public func cancel(_ id: UUID) async throws {
        try await ensureLoaded()
        guard let request = requests[id], !unpersisted.contains(id) else { throw OutboxError.notFound(id) }
        switch request.state {
        case .inFlight:
            throw OutboxError.requestInFlight(id)
        case .succeeded:
            throw OutboxError.alreadySucceeded(id)
        case .pending, .deadLettered:
            break
        }
        requests[id] = nil
        do {
            try await store.remove(id: request.id)
        } catch {
            requests[id] = request
            pump()
            throw error
        }
        broadcaster.yield(.cancelled(request))
        pump()
    }

    /// Removes every waiting and dead-lettered request, for example when the user signs out.
    ///
    /// Requests already in flight finish normally.
    ///
    /// - Returns: The number of requests removed.
    @discardableResult
    public func purge() async throws -> Int {
        try await ensureLoaded()
        let removable = requests.values
            .filter { $0.isWaiting && !unpersisted.contains($0.id) }
            .sorted { $0.sequence < $1.sequence }
        for request in removable {
            requests[request.id] = nil
        }
        for (index, request) in removable.enumerated() {
            do {
                try await store.remove(id: request.id)
            } catch {
                for unremoved in removable[index...] {
                    requests[unremoved.id] = unremoved
                }
                pump()
                throw error
            }
            broadcaster.yield(.cancelled(request))
        }
        pump()
        return removable.count
    }

    private func persistableHeaders(of request: URLRequest) -> [String: String] {
        let stripped = Set(configuration.strippedHeaders.map { $0.lowercased() })
        return (request.allHTTPHeaderFields ?? [:]).filter { !stripped.contains($0.key.lowercased()) }
    }

    // MARK: - Background execution (FR-25)

    /// Sends everything that can be sent now, and returns when nothing is left in flight.
    ///
    /// Call it from a `BGAppRefreshTask` or `BGProcessingTask`. It does what ``start()`` does, then
    /// also sends requests that are backing off after a connectivity failure, since a background
    /// launch usually means the network is back. Requests waiting because the server asked for a
    /// delay keep waiting.
    ///
    /// When the background task expires, cancel the task that called `flush()`: it then throws
    /// `CancellationError` at once. Requests already in flight are recorded as in flight, so if the
    /// app is suspended before they finish, they are sent again on the next launch with the same
    /// idempotency key.
    ///
    /// ```swift
    /// BGTaskScheduler.shared.register(forTaskWithIdentifier: "com.example.outbox", using: nil) { task in
    ///     let flush = Task {
    ///         let result = try await outbox.flush()
    ///         task.setTaskCompleted(success: result.remaining == 0)
    ///     }
    ///     task.expirationHandler = { flush.cancel() }
    /// }
    /// ```
    ///
    /// - Returns: What happened during the flush, and how many requests are still to be sent.
    @discardableResult
    public func flush() async throws -> FlushResult {
        try await start()
        let before = outcomeCounts
        skipConnectivityBackoff()
        pump()
        try await waitUntilIdle()

        var result = outcomeCounts
        result.succeeded -= before.succeeded
        result.failed -= before.failed
        result.deadLettered -= before.deadLettered
        result.remaining = requests.values.filter { $0.state == .pending || $0.state == .inFlight }.count
        return result
    }

    // MARK: - Loading

    private func ensureLoaded() async throws {
        if isLoaded { return }
        if let loadTask { return try await loadTask.value }

        let task = Task { try await load() }
        loadTask = task
        do {
            try await task.value
        } catch {
            loadTask = nil  // Allow another attempt, for example after the device is unlocked.
            throw error
        }
    }

    private func load() async throws {
        var loaded: [UUID: QueuedRequest] = [:]
        for var request in try await store.loadAll() {
            if request.state == .inFlight {
                request.state = .pending
                try await store.update(request)
            }
            loaded[request.id] = request
        }
        // Merge rather than replace: nothing can be enqueued before loading finishes, but keep any
        // request already present to be safe.
        requests.merge(loaded) { current, _ in current }
        nextSequence = max(nextSequence, (loaded.values.map(\.sequence).max() ?? 0) + 1)
        isLoaded = true
        startMonitoringNetwork()
    }

    // MARK: - Network

    private func startMonitoringNetwork() {
        guard let networkMonitor, monitorTask == nil else { return }
        let paths = networkMonitor.paths()
        // Weak, so a running monitor does not keep a discarded queue alive.
        monitorTask = Task { [weak self] in
            for await path in paths {
                await self?.networkPathChanged(path)
            }
        }
    }

    /// Applies a network change.
    ///
    /// A usable path only means the network might work, so it never forces a send; real failures
    /// still go through the retry policy. But a new usable path is a good moment to retry requests
    /// that failed for connectivity reasons, so their backoff is skipped (FR-10). Requests backing
    /// off because of the server, such as after a `503`, keep waiting.
    func networkPathChanged(_ path: NetworkPath) {
        let previous = networkPath
        networkPath = path
        guard path != previous, configuration.networkPolicy.allows(path) else { return }

        skipConnectivityBackoff()
        pump()
    }

    /// Makes requests that are backing off after a transport failure due now.
    private func skipConnectivityBackoff() {
        let now = clock.now
        for (id, request) in requests
        where request.state == .pending && request.isWaitingAfterTransportFailure(now: now) {
            requests[id]?.nextAttemptAt = nil
        }
    }

    /// Whether the last reported path lets requests be sent. `true` until the first report, so a
    /// slow monitor never holds the queue.
    private var isNetworkUsable: Bool {
        networkPath.map(configuration.networkPolicy.allows) ?? true
    }

    // MARK: - Sending

    /// Starts every request that may be sent now and schedules a wake-up for the next one due.
    ///
    /// While the network is unusable nothing starts; ``networkPathChanged(_:)`` pumps again when it
    /// returns. Retries that come due meanwhile simply wait for it.
    private func pump() {
        guard isLoaded else { return }
        guard isNetworkUsable, !isPausedForAuthentication else {
            scheduleWake(at: nil)
            resumeIdleWaitersIfIdle()
            return
        }
        let now = clock.now
        pausedHosts = pausedHosts.filter { $0.value > now }
        let plan = LaneScheduler.plan(
            requests: requests.values,
            blocked: unpersisted,
            pausedHosts: pausedHosts,
            now: now,
            maxConcurrent: configuration.maxConcurrentRequests,
            laneFailurePolicy: configuration.laneFailurePolicy
        )
        for request in plan.start {
            var started = request
            started.state = .inFlight
            started.attemptCount += 1
            requests[started.id] = started
            broadcaster.yield(.started(started))
            Task { await send(started, previous: request) }
        }
        scheduleWake(at: plan.wakeAt)
        resumeIdleWaitersIfIdle()
    }

    private func send(_ request: QueuedRequest, previous: QueuedRequest) async {
        let body: RequestBody
        do {
            // Persist the in-flight state first, so a crash during the send is detected at launch.
            try await store.update(request)
            body = try await store.body(for: request.id)
        } catch {
            var retry = previous
            retry.nextAttemptAt = clock.now.addingTimeInterval(Self.storeFailureRetryDelay)
            requests[retry.id] = retry
            pump()
            return
        }

        var urlRequest = makeURLRequest(for: request)
        let generation = credentialGeneration
        if let adapter = configuration.adapter {
            do {
                urlRequest = try await adapter(urlRequest)
            } catch {
                // No credentials, so nothing can be sent. This is not the request's fault, so the
                // attempt is not counted.
                await pauseForAuthentication(restoring: previous)
                return
            }
        }

        let response: HTTPResponse
        do {
            response = try await transport.send(urlRequest, body: body)
        } catch {
            await finish(request, failure: SendFailure(error))
            return
        }

        if response.statusCode == 401, await handleUnauthorized(request, sentWithGeneration: generation) {
            return
        }
        if let failure = classify(response) {
            await finish(request, failure: failure)
        } else {
            await finish(request, response: response)
        }
    }

    /// Records the outcome of an attempt, then looks for more work.
    ///
    /// Memory is updated only after the store, so the request counts as in flight until its outcome
    /// is on disk.
    private func finish(_ request: QueuedRequest, failure: SendFailure) async {
        await handle(failure, for: request)
        pump()
    }

    /// Records a success. With a handler for the request's kind, the response is saved until the
    /// handler has run; otherwise the request is removed at once.
    ///
    /// If a store write fails, the stored request still says in flight, so it is sent again after
    /// relaunch. The idempotency key keeps that retry from creating a duplicate on the server.
    private func finish(_ request: QueuedRequest, response: HTTPResponse) async {
        outcomeCounts.succeeded += 1
        retriedAfterUnauthorized.remove(request.id)
        if handlers[request.kind] == nil {
            try? await store.remove(id: request.id)
            requests[request.id] = nil
        } else {
            var succeeded = request
            succeeded.state = .succeeded
            succeeded.response = response
            succeeded.nextAttemptAt = nil
            try? await store.update(succeeded)
            requests[succeeded.id] = succeeded
            if isStarted {
                startDelivery(of: succeeded)
            }
        }
        broadcaster.yield(.succeeded(request, response))
        pump()
    }

    /// Refreshes credentials after a `401` and queues the request to be sent once more.
    ///
    /// - Returns: `false` if the `401` should be handled as an ordinary failure: there is no refresh
    ///   handler, or the request already got a `401` after a refresh.
    private func handleUnauthorized(_ request: QueuedRequest, sentWithGeneration generation: Int) async -> Bool {
        guard let refresh = configuration.refreshCredentials,
            !retriedAfterUnauthorized.contains(request.id)
        else {
            retriedAfterUnauthorized.remove(request.id)
            return false
        }
        retriedAfterUnauthorized.insert(request.id)

        var retry = request
        retry.state = .pending
        retry.nextAttemptAt = nil
        retry.lastFailure = .http(statusCode: 401, retryAfter: nil)

        if generation == credentialGeneration {
            do {
                try await refreshCredentials(using: refresh)
            } catch {
                await pauseForAuthentication(restoring: retry)
                return true
            }
        }
        try? await store.update(retry)
        requests[retry.id] = retry
        broadcaster.yield(.failed(retry, .http(statusCode: 401, retryAfter: nil), retryAt: clock.now))
        pump()
        return true
    }

    /// Runs `refresh`, or waits for a refresh that is already running.
    private func refreshCredentials(using refresh: @escaping CredentialRefresher) async throws {
        if let refreshTask {
            return try await refreshTask.value
        }
        let task = Task { try await refresh() }
        refreshTask = task
        defer { refreshTask = nil }
        try await task.value
        credentialGeneration += 1
    }

    /// Puts `request` back in the queue as pending and stops sending until ``resume()``.
    ///
    /// The request gets a fresh `401` allowance, since the app will supply new credentials.
    private func pauseForAuthentication(restoring request: QueuedRequest) async {
        if !isPausedForAuthentication {
            isPausedForAuthentication = true
            broadcaster.yield(.pausedForAuthentication)
        }
        retriedAfterUnauthorized.remove(request.id)
        var pending = request
        pending.state = .pending
        try? await store.update(pending)
        requests[pending.id] = pending
        pump()
    }

    private func handle(_ failure: SendFailure, for request: QueuedRequest) async {
        var updated = request
        updated.lastFailure = failure
        let now = clock.now
        switch configuration.retryPolicy.decision(for: failure, request: request, now: now) {
        case .retry(let delay):
            updated.state = .pending
            updated.nextAttemptAt = now.addingTimeInterval(delay)
        case .deadLetter:
            updated.state = .deadLettered
            updated.nextAttemptAt = nil
            if handlers[request.kind] == nil {
                updated.resultDeliveredAt = now
            }
        }
        // The server asked for a pause, so hold every request to it, not only this one.
        if case .http(_, let retryAfter?) = failure {
            let host = LaneScheduler.hostKey(for: request.url)
            let end = now.addingTimeInterval(retryAfter)
            pausedHosts[host] = max(pausedHosts[host] ?? end, end)
        }
        // If this fails, the stored request still says in flight, so it is retried after relaunch.
        try? await store.update(updated)
        requests[updated.id] = updated

        if updated.state == .deadLettered {
            outcomeCounts.deadLettered += 1
            broadcaster.yield(.deadLettered(updated, failure))
            if updated.resultDeliveredAt == nil, isStarted {
                startDelivery(of: updated)
            }
        } else {
            outcomeCounts.failed += 1
            broadcaster.yield(.failed(updated, failure, retryAt: updated.nextAttemptAt ?? now))
        }
    }

    // MARK: - Delivering results

    /// Delivers results saved by an earlier run, or discards those no handler wants.
    private func deliverSavedResults() async {
        let saved = requests.values
            .filter { $0.hasUndeliveredResult && !delivering.contains($0.id) }
            .sorted { $0.sequence < $1.sequence }
        for request in saved {
            if handlers[request.kind] == nil {
                await markResultDelivered(request.id)
            } else {
                startDelivery(of: request)
            }
        }
    }

    private func startDelivery(of request: QueuedRequest) {
        delivering.insert(request.id)
        Task { await deliver(request) }
    }

    private func deliver(_ request: QueuedRequest) async {
        if let handler = handlers[request.kind], let result = RequestResult(request) {
            await handler(result)
        }
        await markResultDelivered(request.id)
        delivering.remove(request.id)
        pump()
    }

    /// Forgets a delivered success, or notes that a dead letter's result was delivered. Does
    /// nothing if the request was retried or cancelled meanwhile.
    private func markResultDelivered(_ id: UUID) async {
        guard var request = requests[id] else { return }
        switch request.state {
        case .succeeded:
            try? await store.remove(id: id)
            requests[id] = nil
        case .deadLettered where request.resultDeliveredAt == nil:
            request.resultDeliveredAt = clock.now
            try? await store.update(request)
            if requests[id]?.state == .deadLettered {
                requests[id] = request
            }
        default:
            break
        }
    }

    private func classify(_ response: HTTPResponse) -> SendFailure? {
        guard !(200..<300).contains(response.statusCode) else { return nil }
        var retryAfter: TimeInterval?
        if response.statusCode == 429 || response.statusCode == 503,
            let value = response.value(forHeader: "Retry-After")
        {
            retryAfter = RetryAfter.parse(value, now: clock.now)
        }
        return .http(statusCode: response.statusCode, retryAfter: retryAfter)
    }

    private func makeURLRequest(for request: QueuedRequest) -> URLRequest {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.allHTTPHeaderFields = request.headers
        if let header = configuration.idempotencyHeaderName {
            urlRequest.setValue(request.idempotencyKey, forHTTPHeaderField: header)
        }
        configuration.networkPolicy.apply(to: &urlRequest)
        return urlRequest
    }

    // MARK: - Timing

    private func scheduleWake(at date: Date?) {
        guard date != wakeAt else { return }
        wakeTask?.cancel()
        wakeAt = date
        guard let date else {
            wakeTask = nil
            return
        }
        wakeTask = Task { [clock] in
            do {
                try await clock.sleep(until: date)
            } catch {
                return
            }
            wake()
        }
    }

    private func wake() {
        wakeAt = nil
        wakeTask = nil
        pump()
    }

    // MARK: - Testing support

    /// Runs the scheduler, then waits until nothing is in flight and nothing is due.
    ///
    /// Requests waiting for a future retry time do not count as work, so this returns while they
    /// wait. Tests call it after advancing their clock.
    func settle() async {
        pump()
        try? await waitUntilIdle()
    }

    /// Waits until nothing is in flight, being written, or being delivered. Throws
    /// `CancellationError` as soon as the calling task is cancelled.
    private func waitUntilIdle() async throws {
        guard !isIdle else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                addIdleWaiter(id, continuation)
            }
        } onCancel: {
            Task { await self.cancelIdleWaiter(id) }
        }
    }

    private func addIdleWaiter(_ id: UUID, _ continuation: CheckedContinuation<Void, any Error>) {
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
        } else if isIdle {
            continuation.resume()
        } else {
            idleWaiters[id] = continuation
        }
    }

    private func cancelIdleWaiter(_ id: UUID) {
        idleWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private var isIdle: Bool {
        unpersisted.isEmpty && delivering.isEmpty && !requests.values.contains { $0.state == .inFlight }
    }

    private func resumeIdleWaitersIfIdle() {
        guard isIdle, !idleWaiters.isEmpty else { return }
        let waiters = idleWaiters.values
        idleWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

extension QueuedRequest {
    /// Waiting to be sent or dead-lettered: not in flight and not finished.
    fileprivate var isWaiting: Bool {
        state == .pending || state == .deadLettered
    }

    /// Whether a result handler still has to hear about this request.
    fileprivate var hasUndeliveredResult: Bool {
        state == .succeeded || (state == .deadLettered && resultDeliveredAt == nil)
    }

    /// Whether the request is backing off after a failure that a better connection could fix.
    fileprivate func isWaitingAfterTransportFailure(now: Date) -> Bool {
        guard case .transport? = lastFailure, let nextAttemptAt else { return false }
        return nextAttemptAt > now
    }
}

/// Errors thrown by ``Outbox``.
public enum OutboxError: Error, Sendable, Hashable {
    /// The request has no URL.
    case missingURL
    /// The request uses `httpBodyStream`, which cannot be saved. Use `httpBody` instead.
    case bodyStreamNotSupported
    /// No request with this ID is in the queue.
    case notFound(UUID)
    /// The request is being sent and cannot be cancelled.
    case requestInFlight(UUID)
    /// The server already accepted the request.
    case alreadySucceeded(UUID)
}
