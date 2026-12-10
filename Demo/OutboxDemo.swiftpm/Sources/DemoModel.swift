import Foundation
import Observation
import Outbox

struct Post: Identifiable, Codable {
    var id: Int
    var title: String
    var isLiked = false
    var comments: [Comment] = []
}

struct Comment: Identifiable, Codable {
    enum Status: String, Codable {
        case sending, sent, failed
    }

    var id = UUID()
    var text: String
    var status = Status.sending
    var serverID: Int?
}

/// The app's local state, plus the queue that syncs it to the demo server.
@MainActor
@Observable
final class DemoModel {
    var posts: [Post] = [] {
        didSet { save() }
    }
    var airplaneMode = false {
        didSet { Task { await applyNetworkSettings() } }
    }
    var serverErrors = false {
        didSet { Task { await server.setFailsWithServerError(serverErrors) } }
    }
    private(set) var queue: [QueuedRequest] = []
    private(set) var log: [String] = []
    private(set) var isPaused = false
    private(set) var serverStats = DemoServer.Stats()
    private(set) var startupError: String?

    let server = DemoServer()
    private let network = DemoNetwork()
    private var outbox: Outbox?
    private let api = URL(string: "https://demo.outbox.dev")!

    init() {
        posts = Self.load() ?? (1...3).map { Post(id: $0, title: "Post #\($0)") }
    }

    // MARK: - Setup

    func start() async {
        do {
            let outbox = Outbox(
                store: try FileQueueStore(directory: FileQueueStore.defaultDirectory(named: "demo")),
                transport: server,
                configuration: .init(retryPolicy: .exponential(base: 1, max: 8, maxAttempts: 5)),
                networkMonitor: network
            )
            self.outbox = outbox

            await outbox.on("createComment") { [weak self] result in
                await self?.commentFinished(result)
            }
            Task { [weak self] in
                for await event in outbox.events {
                    await self?.record(event)
                }
            }
            try await outbox.start()
            await refresh()
        } catch {
            startupError = error.localizedDescription
        }
    }

    // MARK: - User actions

    func toggleLike(_ post: Post) async {
        guard let index = posts.firstIndex(where: { $0.id == post.id }) else { return }
        posts[index].isLiked.toggle()
        let liked = posts[index].isLiked

        var request = URLRequest(url: api.appendingPathComponent("posts/\(post.id)/like"))
        request.httpMethod = liked ? "PUT" : "DELETE"
        // Only the final state matters, so a newer toggle replaces any that have not been sent.
        try? await outbox?.enqueue(request, kind: "like", dedupe: .replaceQueued("like-\(post.id)"))
        await refresh()
    }

    func addComment(_ text: String, to post: Post) async {
        guard let index = posts.firstIndex(where: { $0.id == post.id }) else { return }
        let comment = Comment(text: text)
        posts[index].comments.append(comment)

        var request = URLRequest(url: api.appendingPathComponent("posts/\(post.id)/comments"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(CommentPayload(text: text))
        // Comments on one post are sent in order.
        try? await outbox?.enqueue(
            request,
            kind: "createComment",
            lane: "post-\(post.id)",
            metadata: ["postID": "\(post.id)", "commentID": comment.id.uuidString]
        )
        await refresh()
    }

    func retry(_ request: QueuedRequest) async {
        try? await outbox?.retry(request.id)
        if let commentID = request.metadata["commentID"] {
            updateComment(commentID) { $0.status = .sending }
        }
        await refresh()
    }

    func cancel(_ request: QueuedRequest) async {
        try? await outbox?.cancel(request.id)
        if let commentID = request.metadata["commentID"], let postID = request.metadata["postID"].flatMap(Int.init),
            let index = posts.firstIndex(where: { $0.id == postID })
        {
            posts[index].comments.removeAll { $0.id.uuidString == commentID }
        }
        await refresh()
    }

    func resume() async {
        await outbox?.resume()
    }

    func reset() async {
        try? await outbox?.purge()
        posts = (1...3).map { Post(id: $0, title: "Post #\($0)") }
        log.removeAll()
        await refresh()
    }

    // MARK: - Results

    private func commentFinished(_ result: RequestResult) {
        guard let commentID = result.request.metadata["commentID"] else { return }
        updateComment(commentID) { comment in
            switch result.outcome {
            case .success(let response):
                comment.status = .sent
                comment.serverID = (try? JSONDecoder().decode([String: Int].self, from: response.body))?["id"]
            case .failure:
                comment.status = .failed
            }
        }
    }

    private func updateComment(_ commentID: String, _ change: (inout Comment) -> Void) {
        for postIndex in posts.indices {
            if let commentIndex = posts[postIndex].comments.firstIndex(where: { $0.id.uuidString == commentID }) {
                change(&posts[postIndex].comments[commentIndex])
            }
        }
    }

    private func record(_ event: QueueEvent) async {
        log.insert("\(Date.now.formatted(date: .omitted, time: .standard))  \(event.summary)", at: 0)
        log = Array(log.prefix(50))
        if case .pausedForAuthentication = event { isPaused = true }
        if case .resumed = event { isPaused = false }
        await refresh()
    }

    private func refresh() async {
        queue = (try? await outbox?.queuedRequests()) ?? []
        serverStats = await server.stats
    }

    private func applyNetworkSettings() async {
        await server.setAirplaneMode(airplaneMode)
        network.setOnline(!airplaneMode)
    }

    // MARK: - Persistence of the demo's own state

    private static let storageKey = "OutboxDemo.posts"

    private static func load() -> [Post]? {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return nil }
        return try? JSONDecoder().decode([Post].self, from: data)
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(posts), forKey: Self.storageKey)
    }
}

extension QueueEvent {
    var summary: String {
        switch self {
        case .enqueued(let request): "enqueued \(request.kind)"
        case .started(let request): "sending \(request.kind) (attempt \(request.attemptCount))"
        case .succeeded(let request, let response): "\(request.kind) succeeded: \(response.statusCode)"
        case .failed(let request, let failure, let retryAt):
            "\(request.kind) failed (\(failure.summary)), retry in \(max(0, Int(retryAt.timeIntervalSinceNow.rounded())))s"
        case .deadLettered(let request, let failure): "\(request.kind) dead-lettered: \(failure.summary)"
        case .cancelled(let request): "\(request.kind) cancelled"
        case .pausedForAuthentication: "paused for authentication"
        case .resumed: "resumed"
        }
    }
}

extension SendFailure {
    var summary: String {
        switch self {
        case .transport(let code): URLError.Code(rawValue: code) == .notConnectedToInternet ? "offline" : "network error \(code)"
        case .http(let statusCode, _): "HTTP \(statusCode)"
        }
    }
}
