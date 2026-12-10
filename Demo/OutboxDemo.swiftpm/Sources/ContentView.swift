import Outbox
import SwiftUI

struct ContentView: View {
    @Environment(DemoModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            List {
                if let error = model.startupError {
                    Section { Label(error, systemImage: "exclamationmark.triangle") }
                }

                Section {
                    Toggle(isOn: $model.airplaneMode) { Label("Airplane mode", systemImage: "airplane") }
                    Toggle(isOn: $model.serverErrors) { Label("Server returns 503", systemImage: "server.rack") }
                } header: {
                    Text("Conditions")
                } footer: {
                    Text(
                        "Server processed \(model.serverStats.processed) requests and ignored "
                            + "\(model.serverStats.deduplicated) repeats thanks to idempotency keys."
                    )
                }

                Section {
                    ForEach(model.posts) { post in
                        PostRow(post: post)
                    }
                } header: {
                    Text("Posts")
                } footer: {
                    Text("Comments containing \u{201C}spam\u{201D} are rejected by the server with 422.")
                }

                Section("Queue (\(model.queue.count))") {
                    if model.queue.isEmpty {
                        Text("Empty").foregroundStyle(.secondary)
                    }
                    ForEach(model.queue) { request in
                        QueueRow(request: request)
                    }
                }

                Section("Events") {
                    ForEach(Array(model.log.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospaced())
                    }
                }
            }
            .navigationTitle("Outbox Demo")
            .toolbar {
                Button("Reset", role: .destructive) { Task { await model.reset() } }
            }
        }
    }
}

struct PostRow: View {
    @Environment(DemoModel.self) private var model
    let post: Post
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(post.title).font(.headline)
                Spacer()
                Button {
                    Task { await model.toggleLike(post) }
                } label: {
                    Image(systemName: post.isLiked ? "heart.fill" : "heart")
                        .foregroundStyle(post.isLiked ? .red : .secondary)
                }
                .buttonStyle(.borderless)
            }
            ForEach(post.comments) { comment in
                HStack {
                    Text(comment.text).font(.subheadline)
                    Spacer()
                    StatusIcon(status: comment.status)
                }
            }
            HStack {
                TextField("Add a comment", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(send)
                Button("Send", action: send)
                    .buttonStyle(.borderless)
                    .disabled(draft.isEmpty)
            }
        }
        .padding(.vertical, 4)
    }

    private func send() {
        let text = draft
        draft = ""
        Task { await model.addComment(text, to: post) }
    }
}

struct StatusIcon: View {
    let status: Comment.Status

    var body: some View {
        switch status {
        case .sending: Image(systemName: "clock").foregroundStyle(.secondary)
        case .sent: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }
}

struct QueueRow: View {
    @Environment(DemoModel.self) private var model
    let request: QueuedRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(request.method) \(request.url.path)").font(.caption.monospaced())
                Spacer()
                Text(stateLabel).font(.caption).foregroundStyle(stateColor)
            }
            Text("\(request.kind) · attempts: \(request.attemptCount)" + (request.lane.map { " · lane \($0)" } ?? ""))
                .font(.caption2)
                .foregroundStyle(.secondary)
            if request.state == .deadLettered {
                HStack {
                    Button("Retry") { Task { await model.retry(request) } }
                    Button("Cancel", role: .destructive) { Task { await model.cancel(request) } }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var stateLabel: String {
        switch request.state {
        case .pending: request.nextAttemptAt.map { $0 > .now ? "retrying soon" : "waiting" } ?? "waiting"
        case .inFlight: "sending"
        case .deadLettered: "dead letter"
        case .succeeded: "delivering result"
        }
    }

    private var stateColor: Color {
        switch request.state {
        case .pending: .orange
        case .inFlight: .blue
        case .deadLettered: .red
        case .succeeded: .green
        }
    }
}
