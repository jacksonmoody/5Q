import FiveQDesign
import FiveQDomain
import Observation
import SwiftUI
import UIKit

struct ReelShareRequest: Identifiable, Hashable {
    let reelID: UUID
    let url: URL
    let idempotencyKey: UUID

    var id: UUID { idempotencyKey }

    init(reel: Reel, idempotencyKey: UUID = UUID()) {
        reelID = reel.id
        url = reel.shareURL
        self.idempotencyKey = idempotencyKey
    }
}

enum EngagementSheetDestination: Identifiable {
    case comments(reelID: UUID)
    case share(ReelShareRequest)

    var id: String {
        switch self {
        case let .comments(reelID):
            "comments-\(reelID.uuidString)"
        case let .share(request):
            "share-\(request.id.uuidString)"
        }
    }
}

@MainActor
@Observable
final class CommentsModel {
    var comments: [ReelComment] = []
    var isLoading = false
    var isLoadingMore = false
    var isSending = false
    var message: String?

    private let reelID: UUID
    private let repository: any EngagementRepository
    private var nextCursor: String?
    private var hasLoaded = false
    private var pendingSubmission: PendingCommentSubmission?

    init(reelID: UUID, repository: any EngagementRepository) {
        self.reelID = reelID
        self.repository = repository
    }

    func load() async {
        guard !hasLoaded, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await repository.comments(reelID: reelID, cursor: nil, limit: 50)
            comments = Self.chronological(page.items)
            nextCursor = page.nextCursor
            hasLoaded = true
            message = nil
        } catch is CancellationError {
            return
        } catch {
            message = "Comments could not be loaded."
        }
    }

    func retry() async {
        hasLoaded = false
        message = nil
        await load()
    }

    func loadMoreIfNeeded(after comment: ReelComment) async {
        guard comment.id == comments.last?.id,
              let nextCursor,
              !isLoadingMore
        else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await repository.comments(
                reelID: reelID,
                cursor: nextCursor,
                limit: 50
            )
            let knownIDs = Set(comments.map(\.id))
            comments.append(contentsOf: page.items.filter { !knownIDs.contains($0.id) })
            comments = Self.chronological(comments)
            self.nextCursor = page.nextCursor
            message = nil
        } catch is CancellationError {
            return
        } catch {
            message = "More comments could not be loaded."
        }
    }

    func send(_ text: String) async -> ReelComment? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isSending,
              !trimmed.isEmpty,
              FiveQEngagementLimits.commentLength(trimmed)
                <= FiveQEngagementLimits.maximumCommentLength
        else { return nil }

        isSending = true
        defer { isSending = false }
        let idempotencyKey: UUID
        if let pendingSubmission, pendingSubmission.text == trimmed {
            idempotencyKey = pendingSubmission.idempotencyKey
        } else {
            idempotencyKey = UUID()
            pendingSubmission = PendingCommentSubmission(
                text: trimmed,
                idempotencyKey: idempotencyKey
            )
        }
        do {
            let comment = try await EngagementRetry.once {
                try await self.repository.addComment(
                    reelID: self.reelID,
                    text: trimmed,
                    idempotencyKey: idempotencyKey
                )
            }
            guard comment.reelID == reelID else {
                message = "The comment response did not match this video."
                return nil
            }
            if !comments.contains(where: { $0.id == comment.id }) {
                comments.append(comment)
                comments = Self.chronological(comments)
            }
            pendingSubmission = nil
            message = nil
            return comment
        } catch is CancellationError {
            return nil
        } catch {
            message = "Your comment was not posted. Please try again."
            return nil
        }
    }

    private static func chronological(_ comments: [ReelComment]) -> [ReelComment] {
        comments.sorted {
            if $0.createdAt == $1.createdAt {
                return $0.id.uuidString < $1.id.uuidString
            }
            return $0.createdAt < $1.createdAt
        }
    }
}

private struct PendingCommentSubmission {
    let text: String
    let idempotencyKey: UUID
}

struct CommentsSheet: View {
    let reelID: UUID
    let onCommentAdded: @MainActor () -> Void

    @State private var model: CommentsModel
    @State private var draft = ""
    @FocusState private var composerIsFocused: Bool
    @Environment(\.dismiss) private var dismiss

    init(
        reelID: UUID,
        repository: any EngagementRepository,
        onCommentAdded: @escaping @MainActor () -> Void
    ) {
        self.reelID = reelID
        self.onCommentAdded = onCommentAdded
        _model = State(initialValue: CommentsModel(reelID: reelID, repository: repository))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                commentsContent
                Divider()
                composer
            }
            .background(FiveQColor.canvas)
            .navigationTitle("Comments")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task { await model.load() }
    }

    @ViewBuilder
    private var commentsContent: some View {
        if model.isLoading && model.comments.isEmpty {
            FiveQLoadingView(message: "Loading comments…")
                .frame(maxHeight: .infinity)
        } else if model.comments.isEmpty {
            VStack(spacing: FiveQSpacing.medium) {
                FiveQEmptyStateView(
                    title: "No Comments Yet",
                    message: model.message ?? "Start the conversation about this video.",
                    systemImage: "bubble.left.and.bubble.right"
                )
                if model.message != nil {
                    Button("Try Again") { Task { await model.retry() } }
                        .buttonStyle(.borderedProminent)
                }
            }
            .frame(maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.comments) { comment in
                        CommentRow(comment: comment)
                            .padding(.horizontal, FiveQSpacing.medium)
                            .padding(.vertical, FiveQSpacing.small + 2)
                            .task { await model.loadMoreIfNeeded(after: comment) }
                        Divider()
                            .padding(.leading, 60)
                    }
                    if model.isLoadingMore {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(FiveQSpacing.medium)
                            .accessibilityLabel("Loading more comments")
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private var composer: some View {
        VStack(alignment: .trailing, spacing: FiveQSpacing.xSmall) {
            if let message = model.message, !model.comments.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(FiveQColor.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Comment error: \(message)")
            }
            HStack(alignment: .bottom, spacing: FiveQSpacing.small) {
                TextField("Add a comment", text: $draft, axis: .vertical)
                    .lineLimit(1 ... 4)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, FiveQSpacing.medium)
                    .padding(.vertical, 11)
                    .background(FiveQColor.surface, in: .rect(cornerRadius: FiveQRadius.large))
                    .overlay {
                        RoundedRectangle(cornerRadius: FiveQRadius.large, style: .continuous)
                            .stroke(FiveQColor.divider, lineWidth: 1)
                    }
                    .focused($composerIsFocused)
                    .submitLabel(.send)
                    .onSubmit(submit)
                    .accessibilityHint("Up to 500 characters")

                Button(action: submit) {
                    Group {
                        if model.isSending {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.headline.weight(.bold))
                        }
                    }
                    .frame(width: 46, height: 46)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
                .disabled(!canSend)
                .accessibilityLabel(model.isSending ? "Posting Comment" : "Post Comment")
            }
            if draftLength > 450 {
                Text("\(draftLength)/\(FiveQEngagementLimits.maximumCommentLength)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(
                        draftLength > FiveQEngagementLimits.maximumCommentLength
                            ? FiveQColor.danger
                            : FiveQColor.secondary
                    )
                    .accessibilityLabel("\(draftLength) of 500 characters")
            }
        }
        .padding(.horizontal, FiveQSpacing.medium)
        .padding(.vertical, FiveQSpacing.small)
        .background(.bar)
    }

    private var canSend: Bool {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !model.isSending
            && !trimmed.isEmpty
            && FiveQEngagementLimits.commentLength(trimmed)
                <= FiveQEngagementLimits.maximumCommentLength
    }

    private var draftLength: Int {
        FiveQEngagementLimits.commentLength(
            draft.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private func submit() {
        guard canSend else { return }
        let text = draft
        Task {
            guard await model.send(text) != nil else { return }
            if draft == text { draft = "" }
            onCommentAdded()
        }
    }
}

private struct CommentRow: View {
    let comment: ReelComment

    var body: some View {
        HStack(alignment: .top, spacing: FiveQSpacing.small) {
            FiveQAvatar(
                imageURL: comment.author.avatarURL,
                name: comment.author.displayName,
                size: 40
            )
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: FiveQSpacing.small) {
                    Text(comment.author.displayName)
                        .font(.subheadline.weight(.semibold))
                    Text("@\(comment.author.handle)")
                        .font(.caption)
                        .foregroundStyle(FiveQColor.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text(
                        comment.createdAt,
                        format: .relative(
                            presentation: .numeric,
                            unitsStyle: .abbreviated
                        )
                    )
                        .font(.caption2)
                        .foregroundStyle(FiveQColor.secondary)
                }
                Text(comment.text)
                    .font(.body)
                    .foregroundStyle(FiveQColor.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(comment.author.displayName) commented: \(comment.text)")
    }
}

struct FeedEngagementRail: View {
    let reel: Reel
    let isLikePending: Bool
    let isMuted: Bool
    let toggleLike: () -> Void
    let openComments: () -> Void
    let share: () -> Void
    let toggleSound: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            FeedEngagementButton(
                systemImage: reel.viewerHasLiked ? "heart.fill" : "heart",
                value: reel.likeCount,
                label: reel.viewerHasLiked ? "Unlike Video" : "Like Video",
                tint: reel.viewerHasLiked ? .pink : .white,
                isPending: isLikePending,
                action: toggleLike
            )
            FeedEngagementButton(
                systemImage: "bubble.left",
                value: reel.commentCount,
                label: "Comments",
                action: openComments
            )
            FeedEngagementButton(
                systemImage: "square.and.arrow.up",
                value: reel.shareCount,
                label: "Share Video",
                action: share
            )
            FeedEngagementButton(
                systemImage: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                label: isMuted ? "Unmute Video" : "Mute Video",
                action: toggleSound
            )
        }
    }
}

private struct FeedEngagementButton: View {
    let systemImage: String
    var value: Int? = nil
    let label: String
    var tint: Color = .white
    var isPending = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                ZStack {
                    Circle()
                        .fill(.black.opacity(0.34))
                        .frame(width: 48, height: 48)
                        .overlay {
                            Circle().stroke(.white.opacity(0.2), lineWidth: 1)
                        }
                    if isPending {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: systemImage)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(tint)
                    }
                }
                if let value {
                    Text(value, format: .number.notation(.compactName))
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
            }
            .frame(minWidth: 52, minHeight: 52)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(isPending)
        .accessibilityLabel(label)
        .accessibilityValue(value.map { String($0) } ?? "")
    }
}

struct DetailEngagementBar: View {
    let reel: Reel
    let isLikePending: Bool
    let isMuted: Bool
    let toggleLike: () -> Void
    let openComments: () -> Void
    let share: () -> Void
    let toggleSound: () -> Void

    var body: some View {
        HStack(spacing: FiveQSpacing.small) {
            detailButton(
                title: reel.likeCount.formatted(.number.notation(.compactName)),
                systemImage: reel.viewerHasLiked ? "heart.fill" : "heart",
                accessibilityLabel: reel.viewerHasLiked ? "Unlike Video" : "Like Video",
                isPending: isLikePending,
                action: toggleLike
            )
            detailButton(
                title: reel.commentCount.formatted(.number.notation(.compactName)),
                systemImage: "bubble.left",
                accessibilityLabel: "Comments",
                action: openComments
            )
            detailButton(
                title: reel.shareCount.formatted(.number.notation(.compactName)),
                systemImage: "square.and.arrow.up",
                accessibilityLabel: "Share Video",
                action: share
            )
            detailButton(
                title: isMuted ? "Muted" : "Sound On",
                systemImage: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                accessibilityLabel: isMuted ? "Unmute Video" : "Mute Video",
                action: toggleSound
            )
        }
    }

    private func detailButton(
        title: String,
        systemImage: String,
        accessibilityLabel: String,
        isPending: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: FiveQSpacing.xSmall) {
                if isPending {
                    ProgressView()
                } else {
                    Image(systemName: systemImage)
                        .font(.headline)
                }
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.glass)
        .disabled(isPending)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(title)
    }
}

struct ReelShareSheet: View {
    let request: ReelShareRequest
    let onCompleted: @MainActor (ReelShareRequest) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ActivityController(url: request.url) { completed in
            if completed { onCompleted(request) }
            dismiss()
        }
        .ignoresSafeArea()
    }
}

private struct ActivityController: UIViewControllerRepresentable {
    let url: URL
    let completion: @MainActor (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(completion: completion)
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(
            activityItems: [url],
            applicationActivities: nil
        )
        controller.completionWithItemsHandler = { [weak coordinator = context.coordinator] _, completed, _, _ in
            Task { @MainActor in
                coordinator?.finish(completed: completed)
            }
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}

    @MainActor
    final class Coordinator {
        private let completion: @MainActor (Bool) -> Void
        private var didFinish = false

        init(completion: @escaping @MainActor (Bool) -> Void) {
            self.completion = completion
        }

        func finish(completed: Bool) {
            guard !didFinish else { return }
            didFinish = true
            completion(completed)
        }
    }
}
