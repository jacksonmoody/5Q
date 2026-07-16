@preconcurrency import AVFoundation
import AVKit
import FiveQDesign
import FiveQDomain
import FiveQMedia
import Observation
import SwiftUI

@MainActor
@Observable
final class FeedModel {
    var reels: [Reel] = []
    var activeReelID: UUID?
    var player: AVPlayer?
    var isLoading = false
    var isLoadingMore = false
    private(set) var pendingLikeReelIDs: Set<UUID> = []
    var isMuted: Bool { soundPreference.isMuted }
    var message: String?

    private let repository: any ReelRepository
    private let engagement: any EngagementRepository
    private let playback: PlaybackCoordinator
    private let soundPreference: PlaybackSoundPreference
    private var sessions: [UUID: PlaybackSession] = [:]
    private var recordingViewReelIDs: Set<UUID> = []
    private var recordedViewReelIDs: Set<UUID> = []
    private var refreshTask: Task<Void, Never>?
    private var failureRecoveryReelID: UUID?
    private var isRecoveringPlayback = false
    private var isEngagementOverlayPresented = false
    private var isForeground = true
    private var presentationGeneration = 0
    private var nextCursor: String?

    init(
        repository: any ReelRepository,
        engagement: any EngagementRepository,
        playback: PlaybackCoordinator,
        soundPreference: PlaybackSoundPreference
    ) {
        self.repository = repository
        self.engagement = engagement
        self.playback = playback
        self.soundPreference = soundPreference
        playback.setMuted(soundPreference.isMuted)
    }

    func load() async {
        guard !isLoading else { return }
        presentationGeneration += 1
        let generation = presentationGeneration
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await repository.feed(cursor: nil, limit: 20)
            guard presentationGeneration == generation else { return }
            reels = page.items
            nextCursor = page.nextCursor
            activeReelID = reels.first?.id
            if let first = reels.first { await present(first) }
            message = nil
        } catch {
            guard presentationGeneration == generation else { return }
            message = "The feed could not be loaded. Please try again later."
        }
    }

    func loadMoreIfNeeded(after reel: Reel) async {
        guard reel.id == reels.last?.id,
              let cursor = nextCursor,
              !isLoadingMore
        else { return }
        let generation = presentationGeneration
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await repository.feed(cursor: cursor, limit: 20)
            guard presentationGeneration == generation else { return }
            let knownIDs = Set(reels.map(\.id))
            reels.append(contentsOf: page.items.filter { !knownIDs.contains($0.id) })
            nextCursor = page.nextCursor
        } catch {
            guard presentationGeneration == generation else { return }
            message = "More videos could not be loaded."
        }
    }

    func present(_ reel: Reel) async {
        guard reel.id != activeReelID || player == nil else { return }
        presentationGeneration += 1
        let generation = presentationGeneration
        activeReelID = reel.id
        failureRecoveryReelID = nil
        do {
            let session: PlaybackSession
            if let cached = sessions[reel.id], cached.expiresAt > .now.addingTimeInterval(60) {
                session = cached
            } else {
                session = try await repository.playbackSession(reelID: reel.id)
                sessions[reel.id] = session
            }
            try await playback.present(
                session: session,
                autoplay: isForeground && !isEngagementOverlayPresented,
                onViewThreshold: { [weak self] mediaURL in
                    await self?.recordView(
                        reelID: reel.id,
                        expectedMediaURL: session.mediaURL,
                        reportedMediaURL: mediaURL
                    )
                },
                onFailure: { [weak self] url in
                    await self?.recoverPlaybackFailure(for: url)
                }
            ) { [weak self] in
                self?.presentationGeneration == generation
                    && self?.activeReelID == reel.id
            }
            guard presentationGeneration == generation,
                  activeReelID == reel.id
            else { return }
            player = playback.player
            schedulePlaybackRefresh(reelID: reel.id, expiresAt: session.expiresAt)
        } catch {
            guard presentationGeneration == generation,
                  activeReelID == reel.id
            else { return }
            player = nil
            message = "This video could not start playing. Try again in a moment."
            return
        }

        if let index = reels.firstIndex(where: { $0.id == reel.id }), reels.indices.contains(index + 1) {
            do {
                let adjacent = reels[index + 1]
                let nextSession = try await repository.playbackSession(reelID: adjacent.id)
                guard presentationGeneration == generation,
                      activeReelID == reel.id
                else { return }
                sessions[adjacent.id] = nextSession
                try await playback.prewarmAdjacent(session: nextSession) { [weak self] in
                    self?.presentationGeneration == generation
                        && self?.activeReelID == reel.id
                }
            } catch {
                // Adjacent prewarming is opportunistic and never interrupts active playback.
            }
        }
    }

    func setForeground(_ foreground: Bool) {
        isForeground = foreground
        playback.setMuted(soundPreference.isMuted)
        playback.setForegroundPlayback(foreground)
        if foreground {
            guard !isEngagementOverlayPresented else { return }
            Task { await refreshAfterForegroundEntryIfNeeded() }
        } else {
            playback.pause()
        }
    }

    func toggleLike(reelID: UUID) async {
        guard !pendingLikeReelIDs.contains(reelID),
              let index = reels.firstIndex(where: { $0.id == reelID })
        else { return }

        let original = reels[index]
        let liked = !original.viewerHasLiked
        let optimisticCount = max(0, original.likeCount + (liked ? 1 : -1))
        reels[index] = original.updatingEngagement(
            likeCount: optimisticCount,
            viewerHasLiked: liked
        )
        pendingLikeReelIDs.insert(reelID)
        defer { pendingLikeReelIDs.remove(reelID) }

        let idempotencyKey = UUID()
        do {
            let result = try await EngagementRetry.once {
                try await self.engagement.setLiked(
                    reelID: reelID,
                    liked: liked,
                    idempotencyKey: idempotencyKey
                )
            }
            guard result.reelID == reelID else { throw EngagementResponseError.mismatchedReel }
            updateReel(reelID) {
                $0.updatingEngagement(
                    likeCount: result.likeCount,
                    viewerHasLiked: result.liked
                )
            }
            message = nil
        } catch is CancellationError {
            rollbackLike(reelID: reelID, to: original)
        } catch {
            rollbackLike(reelID: reelID, to: original)
            message = "Your like could not be saved. Please try again."
        }
    }

    func commentAdded(reelID: UUID) {
        updateReel(reelID) {
            $0.updatingEngagement(commentCount: $0.commentCount + 1)
        }
    }

    func recordCompletedShare(reelID: UUID, idempotencyKey: UUID) async {
        do {
            let result = try await EngagementRetry.once {
                try await self.engagement.recordShare(
                    reelID: reelID,
                    idempotencyKey: idempotencyKey
                )
            }
            guard result.reelID == reelID else { throw EngagementResponseError.mismatchedReel }
            updateReel(reelID) { $0.updatingEngagement(shareCount: result.shareCount) }
            message = nil
        } catch is CancellationError {
            return
        } catch {
            message = "The video was shared, but the share count could not be updated."
        }
    }

    func toggleSound() {
        soundPreference.toggle()
        playback.setMuted(soundPreference.isMuted)
    }

    func setEngagementOverlayPresented(_ isPresented: Bool) {
        isEngagementOverlayPresented = isPresented
        if isPresented {
            playback.pause()
        } else if activeReelID != nil, isForeground {
            playback.play()
        }
    }

    func stop() {
        presentationGeneration += 1
        refreshTask?.cancel()
        playback.reset()
        player = nil
        activeReelID = nil
    }

    private func refreshAfterForegroundEntryIfNeeded() async {
        guard let reelID = activeReelID else { return }
        if let session = sessions[reelID], session.expiresAt > .now.addingTimeInterval(60) {
            playback.play()
            return
        }
        failureRecoveryReelID = nil
        await refreshPlaybackSession(reelID: reelID)
    }

    private func recoverPlaybackFailure(for url: URL) async {
        guard let reelID = activeReelID,
              sessions[reelID]?.mediaURL == url
        else { return }
        guard failureRecoveryReelID != reelID else {
            message = "This video stopped playing. Swipe away and back to try again."
            return
        }
        failureRecoveryReelID = reelID
        await refreshPlaybackSession(reelID: reelID)
    }

    private func refreshPlaybackSession(reelID: UUID) async {
        guard !isRecoveringPlayback, activeReelID == reelID else { return }
        let generation = presentationGeneration
        isRecoveringPlayback = true
        defer { isRecoveringPlayback = false }
        let currentTime = player?.currentTime()
        do {
            let refreshed = try await repository.playbackSession(reelID: reelID)
            guard presentationGeneration == generation,
                  activeReelID == reelID
            else { return }
            sessions[reelID] = refreshed
            try await playback.present(
                session: refreshed,
                autoplay: isForeground && !isEngagementOverlayPresented,
                onViewThreshold: { [weak self] mediaURL in
                    await self?.recordView(
                        reelID: reelID,
                        expectedMediaURL: refreshed.mediaURL,
                        reportedMediaURL: mediaURL
                    )
                },
                onFailure: { [weak self] url in
                    await self?.recoverPlaybackFailure(for: url)
                }
            ) { [weak self] in
                self?.presentationGeneration == generation
                    && self?.activeReelID == reelID
            }
            guard presentationGeneration == generation,
                  activeReelID == reelID
            else { return }
            player = playback.player
            if let currentTime { await player?.seek(to: currentTime) }
            schedulePlaybackRefresh(reelID: reelID, expiresAt: refreshed.expiresAt)
            message = nil
        } catch is CancellationError {
            return
        } catch {
            guard presentationGeneration == generation,
                  activeReelID == reelID
            else { return }
            message = "This video could not resume. Try again in a moment."
        }
    }

    private func schedulePlaybackRefresh(reelID: UUID, expiresAt: Date) {
        refreshTask?.cancel()
        let delay = max(1, expiresAt.timeIntervalSinceNow - 30)
        refreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, activeReelID == reelID else { return }
                failureRecoveryReelID = nil
                await refreshPlaybackSession(reelID: reelID)
            } catch is CancellationError {
                return
            } catch {
                self?.message = "This video paused. Swipe away and back to resume it."
            }
        }
    }

    private func recordView(
        reelID: UUID,
        expectedMediaURL: URL,
        reportedMediaURL: URL
    ) async {
        guard expectedMediaURL == reportedMediaURL,
              sessions[reelID]?.mediaURL == reportedMediaURL,
              activeReelID == reelID,
              !recordedViewReelIDs.contains(reelID),
              recordingViewReelIDs.insert(reelID).inserted
        else { return }
        defer { recordingViewReelIDs.remove(reelID) }
        do {
            let result = try await EngagementRetry.once {
                try await self.engagement.recordView(reelID: reelID)
            }
            guard result.reelID == reelID else { return }
            recordedViewReelIDs.insert(reelID)
            updateReel(reelID) {
                $0.updatingEngagement(uniqueViewCount: result.uniqueViewCount)
            }
        } catch {
            // View recording is non-blocking. A refreshed presentation can retry.
        }
    }

    private func rollbackLike(reelID: UUID, to original: Reel) {
        updateReel(reelID) {
            $0.updatingEngagement(
                likeCount: original.likeCount,
                viewerHasLiked: original.viewerHasLiked
            )
        }
    }

    private func updateReel(_ reelID: UUID, transform: (Reel) -> Reel) {
        guard let index = reels.firstIndex(where: { $0.id == reelID }) else { return }
        reels[index] = transform(reels[index])
    }
}

private enum EngagementResponseError: Error {
    case mismatchedReel
}

@MainActor
struct FeedView: View {
    let dependencies: AppDependencies
    let openAsk: () -> Void
    @State private var model: FeedModel
    @State private var visibleReelID: UUID?
    @Environment(TabRouter.self) private var router
    @Environment(\.scenePhase) private var scenePhase

    init(dependencies: AppDependencies, openAsk: @escaping () -> Void) {
        self.dependencies = dependencies
        self.openAsk = openAsk
        _model = State(initialValue: FeedModel(
            repository: dependencies.repository,
            engagement: dependencies.repository,
            playback: dependencies.playback,
            soundPreference: dependencies.soundPreference
        ))
    }

    var body: some View {
        Group {
            if model.isLoading && model.reels.isEmpty {
                FiveQLoadingView(message: "Loading your feed…")
            } else if model.reels.isEmpty {
                if let message = model.message {
                    FiveQEmptyStateView(
                        title: "Your Feed Is Quiet",
                        message: message,
                        systemImage: "play.rectangle"
                    )
                } else {
                    FiveQEmptyStateView(
                        title: "Your Feed Is Quiet",
                        message: emptyFeedMessage,
                        systemImage: "play.rectangle"
                    )
                    .environment(\.openURL, OpenURLAction { url in
                        guard url == Self.askTabURL else { return .systemAction }
                        openAsk()
                        return .handled
                    })
                }
            } else {
                ZStack(alignment: .top) {
                    ScrollView(.vertical) {
                        LazyVStack(spacing: 0) {
                            ForEach(model.reels) { reel in
                                ReelPage(
                                    reel: reel,
                                    player: model.activeReelID == reel.id ? model.player : nil,
                                    engagement: dependencies.repository,
                                    isLikePending: model.pendingLikeReelIDs.contains(reel.id),
                                    isMuted: model.isMuted,
                                    toggleLike: {
                                        Task { await model.toggleLike(reelID: reel.id) }
                                    },
                                    commentAdded: { model.commentAdded(reelID: reel.id) },
                                    completedShare: { request in
                                        Task {
                                            await model.recordCompletedShare(
                                                reelID: request.reelID,
                                                idempotencyKey: request.idempotencyKey
                                            )
                                        }
                                    },
                                    toggleSound: { model.toggleSound() },
                                    engagementPresentationChanged: {
                                        model.setEngagementOverlayPresented($0)
                                    },
                                    openProfile: { router.navigate(to: .profile(reel.author.id)) },
                                    openReel: { router.navigate(to: .reel(reel.id)) }
                                )
                                .id(reel.id)
                                .containerRelativeFrame(.vertical)
                                .task { await model.loadMoreIfNeeded(after: reel) }
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.paging)
                    .scrollPosition(id: $visibleReelID)
                    .scrollIndicators(.hidden)

                    if let message = model.message {
                        Label(message, systemImage: "exclamationmark.circle.fill")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, FiveQSpacing.medium)
                            .padding(.vertical, FiveQSpacing.small)
                            .background(.black.opacity(0.72), in: .capsule)
                            .padding(.top, FiveQSpacing.small)
                            .padding(.horizontal, FiveQSpacing.medium)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(model.reels.isEmpty ? FiveQColor.canvas : .black)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: FiveQSpacing.small) {
                    Text("5Q")
                        .font(.headline.weight(.black))
                        .foregroundStyle(FiveQColor.action)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task {
            model.setForeground(scenePhase == .active)
            await model.load()
            visibleReelID = model.activeReelID
        }
        .onChange(of: visibleReelID) { _, id in
            guard let reel = model.reels.first(where: { $0.id == id }) else { return }
            Task { await model.present(reel) }
        }
        .onChange(of: scenePhase) { _, phase in
            model.setForeground(phase == .active)
        }
        .onDisappear { model.stop() }
    }

    private static let askTabURL = URL(string: "fiveq://ask")!

    private var emptyFeedMessage: AttributedString {
        var message = AttributedString(
            "Follow someone new and their published answers will appear here."
        )
        if let linkRange = message.range(of: "Follow someone new") {
            message[linkRange].link = Self.askTabURL
            message[linkRange].foregroundColor = FiveQColor.action
            message[linkRange].underlineStyle = Text.LineStyle(pattern: .solid)
        }
        return message
    }
}

private struct ReelPage: View {
    let reel: Reel
    let player: AVPlayer?
    let engagement: any EngagementRepository
    let isLikePending: Bool
    let isMuted: Bool
    let toggleLike: () -> Void
    let commentAdded: @MainActor () -> Void
    let completedShare: @MainActor (ReelShareRequest) -> Void
    let toggleSound: () -> Void
    let engagementPresentationChanged: (Bool) -> Void
    let openProfile: () -> Void
    let openReel: (() -> Void)?

    @State private var presentedSheet: EngagementSheetDestination?

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            if let player {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
            } else {
                ProgressView().tint(.white)
            }
            LinearGradient(
                colors: [.clear, .black.opacity(0.85)],
                startPoint: .center,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
            HStack(alignment: .bottom, spacing: FiveQSpacing.medium) {
                VStack(alignment: .leading, spacing: 10) {
                    Button(action: openProfile) {
                        HStack(spacing: 10) {
                            FiveQAvatar(
                                imageURL: reel.author.avatarURL,
                                name: reel.author.displayName,
                                size: 40
                            )
                            VStack(alignment: .leading, spacing: 1) {
                                Text(reel.author.displayName)
                                    .font(.subheadline.weight(.semibold))
                                Text("@\(reel.author.handle)")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.75))
                            }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open \(reel.author.displayName)'s profile")
                    Text(reel.chapters.first?.questionText ?? "Q&A Video")
                        .font(.title2.weight(.bold))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: FiveQSpacing.medium) {
                        Label(
                            "\(reel.chapters.count) chapter\(reel.chapters.count == 1 ? "" : "s")",
                            systemImage: "rectangle.stack"
                        )
                        Label(
                            reel.uniqueViewCount.formatted(.number.notation(.compactName)),
                            systemImage: "play.fill"
                        )
                        .accessibilityLabel(
                            "\(reel.uniqueViewCount) unique view\(reel.uniqueViewCount == 1 ? "" : "s")"
                        )
                        if let openReel {
                            Spacer(minLength: FiveQSpacing.small)
                            Button("Details", systemImage: "chevron.right", action: openReel)
                                .labelStyle(.titleAndIcon)
                                .buttonStyle(.glass)
                                .tint(.white.opacity(0.16))
                                .accessibilityHint("Opens chapters and follow-up questions")
                        }
                    }
                    .font(.caption)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                FeedEngagementRail(
                    reel: reel,
                    isLikePending: isLikePending,
                    isMuted: isMuted,
                    toggleLike: toggleLike,
                    openComments: { presentedSheet = .comments(reelID: reel.id) },
                    share: { presentedSheet = .share(ReelShareRequest(reel: reel)) },
                    toggleSound: toggleSound
                )
            }
            .foregroundStyle(.white)
            .padding(FiveQSpacing.large)
        }
        .accessibilityIdentifier("feed.reel.\(reel.id.uuidString)")
        .sheet(item: $presentedSheet) { destination in
            switch destination {
            case let .comments(reelID):
                CommentsSheet(
                    reelID: reelID,
                    repository: engagement,
                    onCommentAdded: commentAdded
                )
            case let .share(request):
                ReelShareSheet(request: request, onCompleted: completedShare)
            }
        }
        .onChange(of: presentedSheet?.id) { _, id in
            engagementPresentationChanged(id != nil)
        }
    }

}

@MainActor
struct ProfileReelPlayerView: View {
    let reelID: UUID
    let dependencies: AppDependencies

    @State private var model: ReelDetailModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    init(reelID: UUID, dependencies: AppDependencies) {
        self.reelID = reelID
        self.dependencies = dependencies
        _model = State(initialValue: ReelDetailModel(
            repository: dependencies.repository,
            engagement: dependencies.repository,
            playback: dependencies.playback,
            soundPreference: dependencies.soundPreference
        ))
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()

            if let reel = model.reel {
                ReelPage(
                    reel: reel,
                    player: model.player,
                    engagement: dependencies.repository,
                    isLikePending: model.isLikePending,
                    isMuted: model.isMuted,
                    toggleLike: { Task { await model.toggleLike() } },
                    commentAdded: { model.commentAdded() },
                    completedShare: { request in
                        Task { await model.recordCompletedShare(request) }
                    },
                    toggleSound: { model.toggleSound() },
                    engagementPresentationChanged: {
                        model.setEngagementOverlayPresented($0)
                    },
                    openProfile: { dismiss() },
                    openReel: nil
                )
            } else if let message = model.message {
                ContentUnavailableView(
                    "Video Unavailable",
                    systemImage: "play.slash",
                    description: Text(message)
                )
                .foregroundStyle(.white)
            } else {
                ProgressView("Loading video…")
                    .tint(.white)
                    .foregroundStyle(.white)
            }

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.headline.weight(.bold))
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Close video")
            .padding(FiveQSpacing.medium)
        }
        .task(id: reelID) {
            model.setForeground(scenePhase == .active)
            await model.load(id: reelID)
        }
        .onChange(of: scenePhase) { _, phase in
            model.setForeground(phase == .active)
        }
        .onDisappear { model.stop() }
    }
}

@MainActor
@Observable
final class ReelDetailModel {
    var reel: Reel?
    var player: AVPlayer?
    private(set) var isLikePending = false
    var isMuted: Bool { soundPreference.isMuted }
    var message: String?
    private let repository: any ReelRepository
    private let engagement: any EngagementRepository
    private let playback: PlaybackCoordinator
    private let soundPreference: PlaybackSoundPreference
    private var reelID: UUID?
    private var session: PlaybackSession?
    private var refreshTask: Task<Void, Never>?
    private var isRefreshing = false
    private var failureRecoveryAttempted = false
    private var presentationGeneration = 0
    private var isEngagementOverlayPresented = false
    private var isForeground = true
    private var isRecordingView = false
    private var didRecordView = false

    init(
        repository: any ReelRepository,
        engagement: any EngagementRepository,
        playback: PlaybackCoordinator,
        soundPreference: PlaybackSoundPreference
    ) {
        self.repository = repository
        self.engagement = engagement
        self.playback = playback
        self.soundPreference = soundPreference
        playback.setMuted(soundPreference.isMuted)
    }

    func load(id: UUID) async {
        presentationGeneration += 1
        let generation = presentationGeneration
        reelID = id
        didRecordView = false
        isRecordingView = false
        do {
            async let loadedReel = repository.reel(id: id)
            async let loadedSession = repository.playbackSession(reelID: id)
            let (reel, session) = try await (loadedReel, loadedSession)
            guard presentationGeneration == generation, reelID == id else { return }
            self.reel = reel
            failureRecoveryAttempted = false
            try await install(
                session: session,
                preservingPosition: false,
                generation: generation
            )
        } catch {
            guard presentationGeneration == generation, reelID == id else { return }
            message = "This video could not be loaded."
        }
    }

    func setForeground(_ foreground: Bool) {
        isForeground = foreground
        playback.setMuted(soundPreference.isMuted)
        playback.setForegroundPlayback(foreground)
        guard foreground else {
            playback.pause()
            return
        }
        guard !isEngagementOverlayPresented else { return }
        guard let session else { return }
        if session.expiresAt <= .now.addingTimeInterval(60) {
            failureRecoveryAttempted = false
            Task { await refreshSession() }
        } else {
            playback.play()
        }
    }

    func toggleLike() async {
        guard !isLikePending, let original = reel else { return }
        let liked = !original.viewerHasLiked
        reel = original.updatingEngagement(
            likeCount: max(0, original.likeCount + (liked ? 1 : -1)),
            viewerHasLiked: liked
        )
        isLikePending = true
        defer { isLikePending = false }
        let idempotencyKey = UUID()
        do {
            let result = try await EngagementRetry.once {
                try await self.engagement.setLiked(
                    reelID: original.id,
                    liked: liked,
                    idempotencyKey: idempotencyKey
                )
            }
            guard result.reelID == original.id else {
                throw EngagementResponseError.mismatchedReel
            }
            reel = reel?.updatingEngagement(
                likeCount: result.likeCount,
                viewerHasLiked: result.liked
            )
            message = nil
        } catch is CancellationError {
            rollbackLike(to: original)
        } catch {
            rollbackLike(to: original)
            message = "Your like could not be saved. Please try again."
        }
    }

    func commentAdded() {
        reel = reel?.updatingEngagement(commentCount: (reel?.commentCount ?? 0) + 1)
    }

    func recordCompletedShare(_ request: ReelShareRequest) async {
        guard request.reelID == reel?.id else { return }
        do {
            let result = try await EngagementRetry.once {
                try await self.engagement.recordShare(
                    reelID: request.reelID,
                    idempotencyKey: request.idempotencyKey
                )
            }
            guard result.reelID == request.reelID else {
                throw EngagementResponseError.mismatchedReel
            }
            reel = reel?.updatingEngagement(shareCount: result.shareCount)
            message = nil
        } catch is CancellationError {
            return
        } catch {
            message = "The video was shared, but the share count could not be updated."
        }
    }

    func toggleSound() {
        soundPreference.toggle()
        playback.setMuted(soundPreference.isMuted)
    }

    func setEngagementOverlayPresented(_ isPresented: Bool) {
        isEngagementOverlayPresented = isPresented
        if isPresented {
            playback.pause()
        } else if reelID != nil, isForeground {
            playback.play()
        }
    }

    func stop() {
        presentationGeneration += 1
        refreshTask?.cancel()
        playback.reset()
        player = nil
        session = nil
        reelID = nil
    }

    private func install(
        session: PlaybackSession,
        preservingPosition: Bool,
        generation: Int
    ) async throws {
        let priorTime = preservingPosition ? player?.currentTime() : nil
        try await playback.present(
            session: session,
            autoplay: isForeground && !isEngagementOverlayPresented,
            onViewThreshold: { [weak self] mediaURL in
                await self?.recordView(
                    expectedMediaURL: session.mediaURL,
                    reportedMediaURL: mediaURL
                )
            },
            onFailure: { [weak self] _ in
                await self?.recoverPlaybackFailure()
            },
            shouldPresent: { [weak self] in
                self?.presentationGeneration == generation
            }
        )
        guard presentationGeneration == generation else { throw CancellationError() }
        self.session = session
        player = playback.player
        if let priorTime { await player?.seek(to: priorTime) }
        scheduleRefresh(expiresAt: session.expiresAt)
        message = nil
    }

    private func recordView(
        expectedMediaURL: URL,
        reportedMediaURL: URL
    ) async {
        guard expectedMediaURL == reportedMediaURL,
              session?.mediaURL == reportedMediaURL,
              let reelID,
              reel?.id == reelID,
              !didRecordView,
              !isRecordingView
        else { return }
        isRecordingView = true
        defer { isRecordingView = false }
        do {
            let result = try await EngagementRetry.once {
                try await self.engagement.recordView(reelID: reelID)
            }
            guard result.reelID == reelID else { return }
            didRecordView = true
            reel = reel?.updatingEngagement(uniqueViewCount: result.uniqueViewCount)
        } catch {
            // View recording never interrupts playback. A refreshed session can retry.
        }
    }

    private func rollbackLike(to original: Reel) {
        reel = reel?.updatingEngagement(
            likeCount: original.likeCount,
            viewerHasLiked: original.viewerHasLiked
        )
    }

    private func recoverPlaybackFailure() async {
        guard reelID != nil else { return }
        guard !failureRecoveryAttempted else {
            message = "This video stopped playing. Please try again."
            return
        }
        failureRecoveryAttempted = true
        await refreshSession()
    }

    private func refreshSession() async {
        guard !isRefreshing, let reelID else { return }
        let generation = presentationGeneration
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let refreshed = try await repository.playbackSession(reelID: reelID)
            guard presentationGeneration == generation, self.reelID == reelID else { return }
            try await install(
                session: refreshed,
                preservingPosition: true,
                generation: generation
            )
        } catch {
            guard presentationGeneration == generation, self.reelID == reelID else { return }
            message = "This video could not resume. Please try again."
        }
    }

    private func scheduleRefresh(expiresAt: Date) {
        refreshTask?.cancel()
        let generation = presentationGeneration
        let delay = max(1, expiresAt.timeIntervalSinceNow - 30)
        refreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
                guard let self,
                      !Task.isCancelled,
                      presentationGeneration == generation
                else { return }
                failureRecoveryAttempted = false
                await refreshSession()
            } catch {}
        }
    }
}

@MainActor
struct ReelDetailView: View {
    let reelID: UUID
    let dependencies: AppDependencies
    @State private var model: ReelDetailModel
    @State private var presentedSheet: EngagementSheetDestination?
    @Environment(TabRouter.self) private var router
    @Environment(\.scenePhase) private var scenePhase

    init(reelID: UUID, dependencies: AppDependencies) {
        self.reelID = reelID
        self.dependencies = dependencies
        _model = State(initialValue: ReelDetailModel(
            repository: dependencies.repository,
            engagement: dependencies.repository,
            playback: dependencies.playback,
            soundPreference: dependencies.soundPreference
        ))
    }

    var body: some View {
        List {
            if let reel = model.reel {
                Section {
                    ProfileSummaryRow(profile: reel.author)
                }
                if let player = model.player {
                    VideoPlayer(player: player)
                        .aspectRatio(9 / 16, contentMode: .fit)
                        .listRowInsets(.init())
                }
                Section("Engagement") {
                    DetailEngagementBar(
                        reel: reel,
                        isLikePending: model.isLikePending,
                        isMuted: model.isMuted,
                        toggleLike: { Task { await model.toggleLike() } },
                        openComments: { presentedSheet = .comments(reelID: reel.id) },
                        share: { presentedSheet = .share(ReelShareRequest(reel: reel)) },
                        toggleSound: { model.toggleSound() }
                    )
                    Label(
                        "\(reel.uniqueViewCount.formatted()) unique view\(reel.uniqueViewCount == 1 ? "" : "s")",
                        systemImage: "play.fill"
                    )
                    .font(.subheadline)
                    .foregroundStyle(FiveQColor.secondary)
                }
                Section("Chapters") {
                    ForEach(Array(reel.chapters.enumerated()), id: \.element.id) { index, chapter in
                        HStack(alignment: .top, spacing: FiveQSpacing.medium) {
                            Text("\(index + 1)")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(FiveQColor.action)
                                .frame(width: 30, height: 30)
                                .background(FiveQColor.wash, in: .circle)
                            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                                Text(chapter.questionText)
                                    .font(.headline)
                                Text("Asked by @\(chapter.asker.handle) · \(Double(chapter.timelineStartMilliseconds) / 1_000, format: .number.precision(.fractionLength(1)))s")
                                    .font(.caption)
                                    .foregroundStyle(FiveQColor.secondary)
                                Button("Ask a Follow-Up") {
                                    router.sheet = .ask(
                                        recipientID: reel.author.id,
                                        sourceChapterID: chapter.id
                                    )
                                }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(FiveQColor.action)
                            }
                        }
                        .padding(.vertical, FiveQSpacing.xSmall)
                    }
                }
            } else if let message = model.message {
                FiveQEmptyStateView(
                    title: "Video Unavailable",
                    message: message,
                    systemImage: "play.slash"
                )
            } else {
                FiveQLoadingView(message: "Loading video…")
            }
        }
        .fiveQScreenBackground()
        .navigationTitle("Video")
        .task(id: reelID) {
            model.setForeground(scenePhase == .active)
            await model.load(id: reelID)
        }
        .sheet(item: $presentedSheet) { destination in
            switch destination {
            case let .comments(reelID):
                CommentsSheet(
                    reelID: reelID,
                    repository: dependencies.repository,
                    onCommentAdded: { model.commentAdded() }
                )
            case let .share(request):
                ReelShareSheet(request: request) { request in
                    Task { await model.recordCompletedShare(request) }
                }
            }
        }
        .onChange(of: presentedSheet?.id) { _, id in
            model.setEngagementOverlayPresented(id != nil)
        }
        .onChange(of: scenePhase) { _, phase in
            model.setForeground(phase == .active)
        }
        .onDisappear { model.stop() }
    }
}
