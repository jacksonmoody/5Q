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
    private(set) var loadError: String?
    private(set) var nextCursor: String?
    private(set) var hasLoaded = false

    private let reelID: UUID
    private let repository: any EngagementRepository
    private var commentCount: Int
    private let onCommentCountChange: @MainActor (Int) -> Void
    private var pendingSubmission: PendingCommentSubmission?

    init(
        reelID: UUID,
        repository: any EngagementRepository,
        commentCount: Int = 0,
        onCommentCountChange: @escaping @MainActor (Int) -> Void = { _ in }
    ) {
        self.reelID = reelID
        self.repository = repository
        self.commentCount = commentCount
        self.onCommentCountChange = onCommentCountChange
    }

    func load() async {
        guard !hasLoaded, !isLoading else { return }
        loadError = nil
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await repository.comments(reelID: reelID, cursor: nil, limit: 50)
            try Task.checkCancellation()
            comments = Self.chronological(page.items)
            nextCursor = page.nextCursor
            hasLoaded = true
            reconcileCount()
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { loadError = "Comments could not be loaded." }
        }
    }

    func loadMore() async {
        guard let nextCursor, !isLoadingMore else { return }
        loadError = nil
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await repository.comments(
                reelID: reelID,
                cursor: nextCursor,
                limit: 50
            )
            try Task.checkCancellation()
            var knownIDs = Set(comments.map(\.id))
            comments.append(contentsOf: page.items.filter { knownIDs.insert($0.id).inserted })
            comments = Self.chronological(comments)
            self.nextCursor = page.nextCursor == nextCursor ? nil : page.nextCursor
            reconcileCount()
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { loadError = "More comments could not be loaded." }
        }
    }

    func send(_ text: String) async -> ReelComment? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasLoaded, !isSending,
              !trimmed.isEmpty,
              FiveQEngagementLimits.commentLength(trimmed)
                <= FiveQEngagementLimits.maximumCommentLength
        else { return nil }

        isSending = true
        message = nil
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
                reconcileCount(posted: true)
            }
            pendingSubmission = nil
            message = nil
            return comment
        } catch is CancellationError {
            return nil
        } catch {
            message = "We couldn’t confirm your comment was posted. Please try again."
            return nil
        }
    }

    private func reconcileCount(posted: Bool = false) {
        // A partial page is a lower bound. A concurrent page can also contain
        // our own post before the send response reaches the device.
        let count = max(comments.count, commentCount + (posted ? 1 : 0))
        guard count > commentCount else { return }
        commentCount = count
        onCommentCountChange(count)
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
    @State private var model: CommentsModel
    @State private var draft = ""
    @State private var postedCommentID: UUID?
    @State private var detent: PresentationDetent = .medium
    @FocusState private var composing: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        reelID: UUID,
        repository: any EngagementRepository,
        commentCount: Int = 0,
        onCommentCountChange: @escaping @MainActor (Int) -> Void
    ) {
        _model = State(initialValue: CommentsModel(
            reelID: reelID,
            repository: repository,
            commentCount: commentCount,
            onCommentCountChange: onCommentCountChange
        ))
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                // Keep the same scroll view through loading, posting and
                // detent changes so the sheet never swaps its scroll target.
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        commentsContent
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        Divider()
                        composer
                    }
                }
                .onChange(of: postedCommentID) { _, id in
                    guard let id else { return }
                    withAnimation(reduceMotion ? nil : .default) {
                        proxy.scrollTo(id, anchor: .bottom)
                    }
                }
            }
            .background(FiveQColor.canvas)
            .navigationTitle("Comments")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .disabled(model.isSending)
                }
            }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationBackground(FiveQColor.canvas)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(model.isSending)
        .onChange(of: composing) { _, focused in
            // Commit to the expanded sheet while editing. Otherwise iOS
            // temporarily expands a medium sheet and collapses the list as
            // keyboard and sheet safe areas change independently.
            if focused { detent = .large }
        }
        .task { await model.load() }
    }

    @ViewBuilder
    private var commentsContent: some View {
        if !model.hasLoaded && model.loadError == nil {
            HStack(spacing: FiveQSpacing.small) {
                Circle().frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                    Capsule().frame(maxWidth: 116).frame(height: 12)
                    Capsule().frame(maxWidth: 220).frame(height: 14)
                }
                Spacer(minLength: 0)
                ProgressView().controlSize(.small)
            }
            .foregroundStyle(FiveQColor.divider)
            .padding(.horizontal, FiveQSpacing.medium)
            .padding(.vertical, FiveQSpacing.small + 2)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Loading comments")
        } else if model.comments.isEmpty {
            VStack(spacing: FiveQSpacing.medium) {
                FiveQEmptyStateView(
                    title: model.loadError == nil ? "No Comments Yet" : "Comments Unavailable",
                    message: model.loadError ?? "Start the conversation about this video.",
                    systemImage: model.loadError == nil ? "bubble.left.and.bubble.right" : "wifi.exclamationmark"
                )
                if model.loadError != nil {
                    Button("Try Again") { Task { await model.load() } }
                        .buttonStyle(.borderedProminent)
                        .tint(FiveQColor.action)
                        .foregroundStyle(FiveQColor.onAction)
                }
            }
            .frame(maxWidth: .infinity)
        } else {
            ForEach(model.comments) { comment in
                CommentRow(comment: comment)
                    .padding(.horizontal, FiveQSpacing.medium)
                    .padding(.vertical, FiveQSpacing.small + 2)
                    .id(comment.id)
                Divider().padding(.leading, 60)
            }
            if let error = model.loadError {
                VStack(spacing: FiveQSpacing.small) {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(FiveQColor.secondary)
                    Button("Try Again") { Task { await model.loadMore() } }
                        .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
                .padding(FiveQSpacing.medium)
            } else if let cursor = model.nextCursor {
                // A posted comment can stay last across multiple pages.
                // Advance using the server cursor, independent of row identity.
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(FiveQSpacing.medium)
                    .accessibilityLabel("Loading more comments")
                    .task(id: cursor) { await model.loadMore() }
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .trailing, spacing: FiveQSpacing.xSmall) {
            if let message = model.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(FiveQColor.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Comment error: \(message)")
            }
            HStack(alignment: .bottom, spacing: FiveQSpacing.small) {
                TextField("Add a comment", text: $draft, axis: .vertical)
                    .focused($composing)
                    .lineLimit(1 ... 4)
                    .textFieldStyle(.plain)
                    .foregroundStyle(FiveQColor.ink)
                    .padding(.horizontal, FiveQSpacing.medium)
                    .padding(.vertical, 11)
                    .background(FiveQColor.surface, in: .rect(cornerRadius: FiveQRadius.large))
                    .overlay {
                        RoundedRectangle(cornerRadius: FiveQRadius.large, style: .continuous)
                            .stroke(FiveQColor.divider, lineWidth: 1)
                    }
                    .onChange(of: draft) { model.message = nil }
                    .submitLabel(.send)
                    .onSubmit(submit)
                    .accessibilityIdentifier("comments.draft")
                    .accessibilityHint("Up to \(FiveQEngagementLimits.maximumCommentLength) characters")

                Button(action: submit) {
                    Group {
                        if model.isSending {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.headline.weight(.bold))
                        }
                    }
                    .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
                .tint(FiveQColor.action)
                .foregroundStyle(canSend ? FiveQColor.onAction : FiveQColor.secondary)
                .controlSize(.large)
                .disabled(!canSend)
                .accessibilityLabel(model.isSending ? "Posting Comment" : "Post Comment")
                .accessibilityIdentifier("comments.send")
            }
            if draftLength > 450 {
                Text("\(draftLength)/\(FiveQEngagementLimits.maximumCommentLength)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(
                        draftLength > FiveQEngagementLimits.maximumCommentLength
                            ? FiveQColor.danger
                            : FiveQColor.secondary
                    )
                    .accessibilityLabel("\(draftLength) of \(FiveQEngagementLimits.maximumCommentLength) characters")
            }
        }
        .padding(.horizontal, FiveQSpacing.medium)
        .padding(.vertical, FiveQSpacing.small)
        .background(.bar)
    }

    private var canSend: Bool {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.hasLoaded && !model.isSending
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
            guard let comment = await model.send(text) else { return }
            if draft == text { draft = "" }
            postedCommentID = comment.id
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
                        .lineLimit(1)
                        .layoutPriority(1)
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
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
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
    @Environment(\.controlSize) private var controlSize
    let reel: Reel
    let isLikePending: Bool
    let isMuted: Bool
    let toggleLike: () -> Void
    let openComments: () -> Void
    let share: () -> Void
    let toggleSound: () -> Void

    var body: some View {
        VStack(spacing: controlSize == .small ? 4 : 14) {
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
    @Environment(\.controlSize) private var controlSize
    let systemImage: String
    var value: Int? = nil
    let label: String
    var tint: Color = .white
    var isPending = false
    let action: () -> Void

    var body: some View {
        let compact = controlSize == .small
        let diameter: CGFloat = compact ? 44 : 48
        Button(action: action) {
            VStack(spacing: compact ? 1 : 3) {
                ZStack {
                    Circle()
                        .fill(.black.opacity(0.34))
                        .frame(width: diameter, height: diameter)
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
            .frame(minWidth: 52, minHeight: compact ? 44 : 52)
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
