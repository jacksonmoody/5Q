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
    private(set) var hasLoaded = false
    var isLoadingMore = false
    private(set) var pendingLikeReelIDs: Set<UUID> = []
    private(set) var playbackError: String?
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
    private var feedGeneration = 0
    private var nextCursor: String?
    private(set) var pageFailed = false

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

    func load(restoring reelID: UUID? = nil) async {
        guard !isLoading else { return }
        feedGeneration += 1
        let request = feedGeneration
        isLoadingMore = false
        pageFailed = false
        presentationGeneration += 1
        let generation = presentationGeneration
        isLoading = true
        defer { if feedGeneration == request { isLoading = false } }
        do {
            // Returning from a profile or video detail should preserve the
            // selected video, but a changed follow list must still take effect.
            let previousIndex = reels.firstIndex { $0.id == reelID }
            let limit = (previousIndex ?? 0) < 20 ? 20 : 50
            var page = try await repository.feed(cursor: nil, limit: limit)
            guard !Task.isCancelled, presentationGeneration == generation else { return }
            var refreshed = page.items
            while let previousIndex, refreshed.count <= previousIndex,
                  !refreshed.contains(where: { $0.id == reelID }),
                  let cursor = page.nextCursor {
                let next = try await repository.feed(cursor: cursor, limit: limit)
                guard !Task.isCancelled, presentationGeneration == generation else { return }
                guard !next.items.isEmpty, next.nextCursor != cursor else { break }
                refreshed.append(contentsOf: next.items)
                page = next
            }
            reels = refreshed
            hasLoaded = true
            nextCursor = page.nextCursor
            message = nil
            if let target = reels.first(where: { $0.id == reelID }) ?? reels.first {
                await present(target)
            } else {
                stop()
            }
        } catch {
            guard !Task.isCancelled, presentationGeneration == generation else { return }
            if activeReelID == nil {
                reels = []
                nextCursor = nil
            }
            message = "The feed could not be loaded. Please try again later."
        }
    }

    func loadMoreIfNeeded(after reel: Reel) async {
        guard reel.id == reels.last?.id,
              let cursor = nextCursor,
              !isLoading, !isLoadingMore
        else { return }
        // Scrolling changes the playback generation, but not the feed's cursor.
        let generation = feedGeneration
        pageFailed = false
        isLoadingMore = true
        defer { if generation == feedGeneration { isLoadingMore = false } }
        do {
            let page = try await repository.feed(cursor: cursor, limit: 20)
            guard !Task.isCancelled, feedGeneration == generation else { return }
            var knownIDs = Set(reels.map(\.id))
            reels.append(contentsOf: page.items.filter { knownIDs.insert($0.id).inserted })
            nextCursor = page.nextCursor == cursor ? nil : page.nextCursor
        } catch {
            guard !Task.isCancelled, feedGeneration == generation else { return }
            pageFailed = true
        }
    }

    func present(_ reel: Reel) async {
        guard reel.id != activeReelID || player == nil else { return }
        presentationGeneration += 1
        let generation = presentationGeneration
        // Never keep the previous answer audible under a different question
        // while the next signed media URL is loading or if it fails.
        refreshTask?.cancel()
        playback.pause()
        player = nil
        playbackError = nil
        message = nil
        activeReelID = reel.id
        failureRecoveryReelID = nil
        do {
            let session: PlaybackSession
            if let cached = sessions[reel.id], cached.expiresAt > .now.addingTimeInterval(60) {
                session = cached
            } else {
                session = try await repository.playbackSession(reelID: reel.id)
                guard presentationGeneration == generation, activeReelID == reel.id else { return }
                sessions[reel.id] = session
            }
            try await playback.present(
                session: session,
                autoplay: true,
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
            sessions[reel.id] = nil
            playbackError = "This video couldn’t start playing."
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

    func retryPlayback() async {
        guard playbackError != nil,
              let reel = reels.first(where: { $0.id == activeReelID }) else { return }
        // A failed player can still have an unexpired session and a current item.
        sessions[reel.id] = nil
        player = nil
        await present(reel)
    }

    func setForeground(_ foreground: Bool) {
        isForeground = foreground
        playback.setMuted(soundPreference.isMuted)
        playback.setForegroundPlayback(foreground && !isEngagementOverlayPresented)
        guard foreground, !isEngagementOverlayPresented, player != nil else { return }
        Task { await refreshAfterForegroundEntryIfNeeded() }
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

    func updateCommentCount(_ count: Int, reelID: UUID) {
        updateReel(reelID) {
            $0.updatingEngagement(commentCount: max($0.commentCount, count))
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
            updateReel(reelID) { $0.updatingEngagement(shareCount: max($0.shareCount, result.shareCount)) }
            message = nil
        } catch is CancellationError {
            return
        } catch {
            message = "The video was shared, but the share count could not be updated."
        }
    }

    func toggleSound() {
        setMuted(!isMuted)
    }

    func setMuted(_ muted: Bool) {
        playback.setMuted(muted)
        soundPreference.isMuted = playback.isMuted
        if muted != playback.isMuted { message = "Audio is unavailable. Try unmuting again." }
    }

    func setEngagementOverlayPresented(_ isPresented: Bool) {
        isEngagementOverlayPresented = isPresented
        setForeground(isForeground)
    }

    func stop() {
        feedGeneration += 1
        isLoading = false
        isLoadingMore = false
        presentationGeneration += 1
        refreshTask?.cancel()
        playback.reset()
        player = nil
        playbackError = nil
        activeReelID = nil
    }

    private func refreshAfterForegroundEntryIfNeeded() async {
        guard let reelID = activeReelID, player != nil, isForeground,
              !isEngagementOverlayPresented else { return }
        if let session = sessions[reelID], session.expiresAt > .now.addingTimeInterval(60) {
            playback.resumeIfNeeded()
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
            playbackError = "This video stopped playing."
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
        do {
            let refreshed = try await repository.playbackSession(reelID: reelID)
            guard presentationGeneration == generation,
                  activeReelID == reelID
            else { return }
            sessions[reelID] = refreshed
            let currentTime = player?.currentTime()
            let shouldPlay = playback.intendsToPlay || failureRecoveryReelID == reelID
            try await playback.present(
                session: refreshed,
                autoplay: false,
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
            guard presentationGeneration == generation, activeReelID == reelID else { return }
            if shouldPlay { playback.play() }
            schedulePlaybackRefresh(reelID: reelID, expiresAt: refreshed.expiresAt)
            playbackError = nil
        } catch is CancellationError {
            return
        } catch {
            guard presentationGeneration == generation,
                  activeReelID == reelID
            else { return }
            playbackError = "This video couldn’t resume."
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
            } catch {
                // Changing videos cancels the scheduled refresh.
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
    @State private var returningReelID: UUID?
    @Environment(TabRouter.self) private var router
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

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
            if model.reels.isEmpty {
                if let message = model.message, !model.isLoading {
                    VStack(spacing: FiveQSpacing.small) {
                        FiveQEmptyStateView(
                            title: "Feed Unavailable",
                            message: message,
                            systemImage: "wifi.exclamationmark"
                        )
                        Button("Try Again") {
                            Task {
                                await model.load()
                                visibleReelID = model.activeReelID
                            }
                        }
                        .fiveQSecondaryAction()
                    }
                } else if model.hasLoaded && model.message == nil {
                    DiscoveryEmptyView(
                        title: "Your feed is empty",
                        message: "Follow more people to get the latest answers"
                    ) {
                        FiveQBrandMark(size: 84)
                            .accessibilityLabel("5Q")
                    } action: {
                        Button(action: openAsk) {
                            Label("Find People", systemImage: "person.badge.plus")
                                .frame(maxWidth: .infinity)
                        }
                        .accessibilityIdentifier("home.findPeople")
                    }
                } else {
                    FiveQDelayedProgress("Loading your feed")
                }
            } else {
                ZStack(alignment: .top) {
                    GeometryReader { viewport in
                        let pageWidth = viewport.size.width
                            + viewport.safeAreaInsets.leading + viewport.safeAreaInsets.trailing
                        let pageHeight = viewport.size.height
                            + viewport.safeAreaInsets.top + viewport.safeAreaInsets.bottom
                        ScrollView(.vertical) {
                            LazyVStack(spacing: 0) {
                                ForEach(model.reels) { reel in
                                    ReelPage(
                                        reel: reel,
                                        player: model.activeReelID == reel.id ? model.player : nil,
                                        playbackError: model.activeReelID == reel.id ? model.playbackError : nil,
                                        retryPlayback: { Task { await model.retryPlayback() } },
                                        engagement: dependencies.repository,
                                        isLikePending: model.pendingLikeReelIDs.contains(reel.id),
                                        isMuted: model.isMuted,
                                        toggleLike: {
                                            Task { await model.toggleLike(reelID: reel.id) }
                                        },
                                        commentCountChanged: { model.updateCommentCount($0, reelID: reel.id) },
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
                                        openProfile: {
                                            returningReelID = reel.id
                                            router.navigate(to: .profile(reel.author.id))
                                        },
                                        openReel: {
                                            returningReelID = reel.id
                                            router.navigate(to: .reel(reel.id))
                                        },
                                        controlsInsets: viewport.safeAreaInsets,
                                        compactActions: pageHeight < 760 && pageWidth < pageHeight
                                    )
                                    .id(reel.id)
                                    .frame(width: pageWidth, height: pageHeight)
                                    .clipped()
                                    .task(id: model.isLoading) { await model.loadMoreIfNeeded(after: reel) }
                                }
                            }
                            .scrollTargetLayout()
                        }
                        .scrollTargetBehavior(.paging)
                        .scrollPosition(id: $visibleReelID)
                        .scrollIndicators(.hidden)
                        .contentMargins(.all, 0, for: .scrollContent)
                        .ignoresSafeArea(.container)
                    }
                    // The keyboard belongs to the presented composer. Keep
                    // page height, scroll position and video framing stable.
                    .ignoresSafeArea(.keyboard, edges: .bottom)

                    if let message = model.message {
                        Label(message, systemImage: "exclamationmark.circle.fill")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, FiveQSpacing.medium)
                            .padding(.vertical, FiveQSpacing.small)
                            .background(.black.opacity(0.72), in: .capsule)
                            .padding(.top, FiveQSpacing.small)
                            .padding(.horizontal, FiveQSpacing.medium)
                    } else if model.pageFailed, let last = model.reels.last, last.id == visibleReelID {
                        Button("Retry Loading More Videos", systemImage: "arrow.clockwise") {
                            Task { await model.loadMoreIfNeeded(after: last) }
                        }
                        .buttonStyle(.glass)
                        .foregroundStyle(.white)
                        .padding(.top, FiveQSpacing.small)
                    } else {
                        // Keep the blue mark consistent over video in either appearance.
                        FiveQBrandMark(size: 22)
                            .environment(\.colorScheme, .dark)
                            .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                            .padding(.top, horizontalSizeClass == .regular ? 18 : 6)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(model.reels.isEmpty ? FiveQColor.canvas : .black)
        .toolbar(.hidden, for: .navigationBar)
        .statusBarHidden(!model.reels.isEmpty)
        .task {
            model.setForeground(scenePhase == .active)
            await model.load(restoring: returningReelID)
            guard !Task.isCancelled else { return }
            returningReelID = nil
            visibleReelID = model.activeReelID
        }
        .onChange(of: visibleReelID) { _, id in
            guard id != model.activeReelID,
                  let reel = model.reels.first(where: { $0.id == id }) else { return }
            Task { await model.present(reel) }
        }
        .onChange(of: scenePhase) { _, phase in
            model.setForeground(phase == .active)
        }
        .onDisappear { model.stop() }
    }
}

private struct PlaybackRetryView: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: FiveQSpacing.medium) {
            Label(message, systemImage: "play.slash")
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.center)
            Button("Try Again", systemImage: "arrow.clockwise", action: retry)
                .buttonStyle(.borderedProminent)
                .tint(FiveQColor.action)
                .foregroundStyle(FiveQColor.onAction)
                .accessibilityIdentifier("video.retry")
        }
        .padding(FiveQSpacing.large)
        .background(.regularMaterial, in: .rect(cornerRadius: FiveQRadius.medium))
        .padding(.horizontal, FiveQSpacing.medium)
        .frame(maxWidth: .infinity)
    }
}

/// AVKit provides the standard playback controls. Aspect fill keeps the
/// footage proportional as the device rotates or the available space changes.
struct FullScreenVideo: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.videoGravity = .resizeAspectFill
        controller.player = player
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: ()) {
        controller.player = nil
    }
}

struct FeedAuthorLabel: View {
    let author: ProfileSummary

    var body: some View {
        HStack(spacing: 10) {
            FiveQAvatar(
                imageURL: author.avatarURL,
                name: author.displayName,
                size: 40
            )
            VStack(alignment: .leading, spacing: 1) {
                Text(author.displayName)
                    .font(.subheadline.weight(.semibold))
                Text("@\(author.handle)")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
    }
}

private struct ReelPage: View {
    let reel: Reel
    let player: AVPlayer?
    let playbackError: String?
    let retryPlayback: () -> Void
    let engagement: any EngagementRepository
    let isLikePending: Bool
    let isMuted: Bool
    let toggleLike: () -> Void
    let commentCountChanged: @MainActor (Int) -> Void
    let completedShare: @MainActor (ReelShareRequest) -> Void
    let toggleSound: () -> Void
    let engagementPresentationChanged: (Bool) -> Void
    let openProfile: () -> Void
    let openReel: (() -> Void)?
    var controlsInsets = EdgeInsets()
    var compactActions = false

    @State private var presentedSheet: EngagementSheetDestination?

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            if let player {
                FullScreenVideo(player: player)
                    .ignoresSafeArea()
                    .onChange(of: player.isMuted, initial: true) { _, muted in
                        if muted != isMuted { toggleSound() }
                    }
            } else if playbackError == nil {
                FiveQDelayedProgress("Loading video").tint(.white)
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
                        FeedAuthorLabel(author: reel.author)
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
                            "\(reel.chapters.count) question\(reel.chapters.count == 1 ? "" : "s")",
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
                                .accessibilityHint("Shows questions and lets you ask a follow-up")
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
                    openComments: {
                        presentedSheet = .comments(CommentsModel(
                            reelID: reel.id,
                            repository: engagement,
                            commentCount: reel.commentCount,
                            onCommentCountChange: commentCountChanged
                        ))
                    },
                    share: { presentedSheet = .share(ReelShareRequest(reel: reel)) },
                    toggleSound: toggleSound
                )
                .controlSize(compactActions ? .small : .regular)
            }
            .foregroundStyle(.white)
            .padding(FiveQSpacing.large)
            .padding(.bottom, controlsInsets.bottom)
            .padding(.leading, controlsInsets.leading)
            .padding(.trailing, controlsInsets.trailing)
        }
        .overlay {
            if let playbackError {
                PlaybackRetryView(message: playbackError, retry: retryPlayback)
            }
        }
        .accessibilityIdentifier("feed.reel.\(reel.id.uuidString)")
        .sheet(item: $presentedSheet) { destination in
            switch destination {
            case let .comments(discussion):
                CommentsSheet(model: discussion)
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
            playback: dependencies.playback.makeIndependentCoordinator(),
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
                    playbackError: model.playbackError,
                    retryPlayback: { Task { await model.retryPlayback() } },
                    engagement: dependencies.repository,
                    isLikePending: model.isLikePending,
                    isMuted: model.isMuted,
                    toggleLike: { Task { await model.toggleLike() } },
                    commentCountChanged: { model.updateCommentCount($0, reelID: reel.id) },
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
                .overlay(alignment: .topLeading) {
                    if let message = model.message {
                        Text(message)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(FiveQSpacing.small)
                            .background(.black.opacity(0.72), in: .rect(cornerRadius: FiveQRadius.medium))
                            .padding(.trailing, 64)
                            .padding(FiveQSpacing.medium)
                    }
                }
            } else if let error = model.playbackError {
                PlaybackRetryView(message: error) { Task { await model.retryPlayback() } }
                    .frame(maxHeight: .infinity)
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
            .foregroundStyle(.white)
            .accessibilityLabel("Close video")
            .padding(FiveQSpacing.medium)
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .statusBarHidden()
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
    private(set) var playbackError: String?
    private(set) var isLikePending = false
    private(set) var checkingFollowUpID: UUID?
    var followUpToConfirm: UUID?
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
        stop()
        let generation = presentationGeneration
        playbackError = nil
        message = nil
        reel = nil
        reelID = id
        didRecordView = false
        isRecordingView = false
        do {
            async let loadedReel = repository.reel(id: id)
            async let loadedSession = repository.playbackSession(reelID: id)
            let (reel, session) = try await (loadedReel, loadedSession)
            guard presentationGeneration == generation, reelID == id else { return }
            guard reel.id == id, session.reelID == id else { throw EngagementResponseError.mismatchedReel }
            self.reel = reel
            failureRecoveryAttempted = false
            try await install(
                session: session,
                preservingPosition: false,
                generation: generation
            )
        } catch {
            guard presentationGeneration == generation, reelID == id else { return }
            playbackError = "This video couldn’t be loaded."
        }
    }

    func retryPlayback() async {
        guard playbackError != nil, let reelID else { return }
        await load(id: reelID)
    }

    func setForeground(_ foreground: Bool) {
        isForeground = foreground
        playback.setMuted(soundPreference.isMuted)
        playback.setForegroundPlayback(foreground && !isEngagementOverlayPresented)
        guard foreground, !isEngagementOverlayPresented else { return }
        guard let session else { return }
        if session.expiresAt <= .now.addingTimeInterval(60) {
            failureRecoveryAttempted = false
            Task { await refreshSession() }
        } else {
            playback.resumeIfNeeded()
        }
    }

    func toggleLike() async {
        guard !isLikePending, let original = reel else { return }
        let generation = presentationGeneration
        let liked = !original.viewerHasLiked
        reel = original.updatingEngagement(
            likeCount: max(0, original.likeCount + (liked ? 1 : -1)),
            viewerHasLiked: liked
        )
        isLikePending = true
        defer { if generation == presentationGeneration { isLikePending = false } }
        let idempotencyKey = UUID()
        do {
            let result = try await EngagementRetry.once {
                try await self.engagement.setLiked(
                    reelID: original.id,
                    liked: liked,
                    idempotencyKey: idempotencyKey
                )
            }
            guard generation == presentationGeneration, reel?.id == original.id else { return }
            guard result.reelID == original.id else {
                throw EngagementResponseError.mismatchedReel
            }
            reel = reel?.updatingEngagement(
                likeCount: result.likeCount,
                viewerHasLiked: result.liked
            )
            message = nil
        } catch is CancellationError {
            if generation == presentationGeneration { rollbackLike(to: original) }
        } catch {
            guard generation == presentationGeneration else { return }
            rollbackLike(to: original)
            message = "Your like could not be saved. Please try again."
        }
    }

    func updateCommentCount(_ count: Int, reelID: UUID) {
        guard let reel, reel.id == reelID, count > reel.commentCount else { return }
        self.reel = reel.updatingEngagement(commentCount: count)
    }

    func prepareFollowUp(
        chapterID: UUID,
        profiles: any ProfileRepository,
        confirmedFollow: Bool = false
    ) async -> AppSheet? {
        guard let reel, reel.id == reelID, checkingFollowUpID == nil,
              reel.chapters.contains(where: { $0.id == chapterID }) else { return nil }
        let generation = presentationGeneration
        checkingFollowUpID = chapterID
        followUpToConfirm = nil
        message = nil
        defer { if generation == presentationGeneration { checkingFollowUpID = nil } }
        do {
            // Shared video links are readable even if you don't follow the
            // author. Check before accepting a draft the server would reject.
            let author: ProfileSummary
            if confirmedFollow {
                let result = try await profiles.setFollowing(profileID: reel.author.id, following: true)
                guard generation == presentationGeneration, !Task.isCancelled else { return nil }
                guard result.profileID == reel.author.id, result.following else {
                    message = "Couldn’t follow this person. Please try again."
                    return nil
                }
                author = reel.author
            } else {
                let profile = try await profiles.profile(id: reel.author.id)
                guard generation == presentationGeneration, !Task.isCancelled else { return nil }
                guard profile.id == reel.author.id else { return nil }
                guard profile.isFollowedByViewer else {
                    followUpToConfirm = chapterID
                    return nil
                }
                author = profile.summary
            }
            return .ask(recipient: author, sourceChapterID: chapterID)
        } catch {
            guard generation == presentationGeneration, !Task.isCancelled else { return nil }
            message = "Couldn’t start a follow-up. Please try again."
            return nil
        }
    }

    func recordCompletedShare(_ request: ReelShareRequest) async {
        guard request.reelID == reel?.id else { return }
        let generation = presentationGeneration
        do {
            let result = try await EngagementRetry.once {
                try await self.engagement.recordShare(
                    reelID: request.reelID,
                    idempotencyKey: request.idempotencyKey
                )
            }
            guard generation == presentationGeneration, reel?.id == request.reelID else { return }
            guard result.reelID == request.reelID else {
                throw EngagementResponseError.mismatchedReel
            }
            if let reel {
                self.reel = reel.updatingEngagement(shareCount: max(reel.shareCount, result.shareCount))
            }
            message = nil
        } catch is CancellationError {
            return
        } catch {
            guard generation == presentationGeneration else { return }
            message = "The video was shared, but the share count could not be updated."
        }
    }

    func toggleSound() {
        setMuted(!isMuted)
    }

    func setMuted(_ muted: Bool) {
        playback.setMuted(muted)
        soundPreference.isMuted = playback.isMuted
        if muted != playback.isMuted { message = "Audio is unavailable. Try unmuting again." }
    }

    func setEngagementOverlayPresented(_ isPresented: Bool) {
        isEngagementOverlayPresented = isPresented
        setForeground(isForeground)
    }

    func stop() {
        presentationGeneration += 1
        refreshTask?.cancel()
        playback.reset()
        player = nil
        session = nil
        reelID = nil
        isRefreshing = false
        isLikePending = false
        checkingFollowUpID = nil
        followUpToConfirm = nil
    }

    private func install(
        session: PlaybackSession,
        preservingPosition: Bool,
        generation: Int
    ) async throws {
        let priorTime = preservingPosition ? player?.currentTime() : nil
        let shouldPlay = !preservingPosition || playback.intendsToPlay || failureRecoveryAttempted
        try await playback.present(
            session: session,
            autoplay: false,
            onViewThreshold: { [weak self] mediaURL in
                await self?.recordView(
                    expectedMediaURL: session.mediaURL,
                    reportedMediaURL: mediaURL
                )
            },
            onFailure: { [weak self] _ in
                guard self?.presentationGeneration == generation else { return }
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
        guard presentationGeneration == generation else { throw CancellationError() }
        if shouldPlay { playback.play() }
        scheduleRefresh(expiresAt: session.expiresAt)
        playbackError = nil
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
        let generation = presentationGeneration
        defer { if generation == presentationGeneration { isRecordingView = false } }
        do {
            let result = try await EngagementRetry.once {
                try await self.engagement.recordView(reelID: reelID)
            }
            guard generation == presentationGeneration, result.reelID == reelID else { return }
            didRecordView = true
            reel = reel?.updatingEngagement(uniqueViewCount: result.uniqueViewCount)
        } catch {
            // View recording never interrupts playback. A refreshed session can retry.
        }
    }

    private func rollbackLike(to original: Reel) {
        guard reel?.id == original.id else { return }
        reel = reel?.updatingEngagement(
            likeCount: original.likeCount,
            viewerHasLiked: original.viewerHasLiked
        )
    }

    private func recoverPlaybackFailure() async {
        guard reelID != nil else { return }
        guard !failureRecoveryAttempted else {
            playbackError = "This video stopped playing."
            return
        }
        failureRecoveryAttempted = true
        await refreshSession()
    }

    private func refreshSession() async {
        guard !isRefreshing, let reelID else { return }
        let generation = presentationGeneration
        isRefreshing = true
        defer { if generation == presentationGeneration { isRefreshing = false } }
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
            playbackError = "This video couldn’t resume."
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
    let viewerProfileID: UUID?
    let dependencies: AppDependencies
    @State private var model: ReelDetailModel
    @State private var presentedSheet: EngagementSheetDestination?
    @State private var questionsAtTop = false
    @Environment(TabRouter.self) private var router
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(reelID: UUID, viewerProfileID: UUID?, dependencies: AppDependencies) {
        self.reelID = reelID
        self.viewerProfileID = viewerProfileID
        self.dependencies = dependencies
        _model = State(initialValue: ReelDetailModel(
            repository: dependencies.repository,
            engagement: dependencies.repository,
            playback: dependencies.playback.makeIndependentCoordinator(),
            soundPreference: dependencies.soundPreference
        ))
    }

    var body: some View {
        GeometryReader { space in
            if let reel = model.reel {
                let wide = space.size.width >= 600 && space.size.width > space.size.height
                let height = space.size.height + space.safeAreaInsets.top
                if wide {
                    HStack(spacing: 0) {
                        playerView(reel, wide: true)
                            .frame(width: min(space.size.width * 0.48, (height + space.safeAreaInsets.bottom) * 9 / 16))
                            .ignoresSafeArea(edges: .vertical)
                        ScrollView {
                            details(reel, wide: true)
                        }
                        .onAppear { questionsAtTop = false }
                    }
                } else {
                    // With side tabs, use the space behind the home indicator as well.
                    let sideTabs = space.safeAreaInsets.trailing > 0
                    let availableHeight = height + (sideTabs ? space.safeAreaInsets.bottom : 0)
                    let playerHeight = min(space.size.width * 16 / 9, availableHeight)
                    let headerTop = space.safeAreaInsets.top
                    ScrollView {
                        VStack(spacing: 0) {
                            playerView(reel, wide: false)
                                .frame(height: playerHeight)
                            details(reel, wide: false)
                        }
                    }
                    .onScrollGeometryChange(for: Bool.self) { scroll in
                        !sideTabs && scroll.contentOffset.y + scroll.contentInsets.top > playerHeight - headerTop
                    } action: { _, atTop in
                        questionsAtTop = atTop
                    }
                    .scrollEdgeEffectHidden(true, for: .top)
                    .ignoresSafeArea(edges: .top)
                }
            } else if let error = model.playbackError {
                PlaybackRetryView(message: error) { Task { await model.retryPlayback() } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                FiveQLoadingView(message: "Loading video…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .fiveQScreenBackground()
        .navigationTitle(questionsAtTop ? "Questions" : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(FiveQColor.canvas, for: .navigationBar)
        .toolbarBackground(questionsAtTop ? .visible : .hidden, for: .navigationBar)
        .alert("Follow to ask a question?", isPresented: Binding(
            get: { model.followUpToConfirm != nil },
            set: { if !$0 { model.followUpToConfirm = nil } }
        ), presenting: model.followUpToConfirm) { chapterID in
            Button("Follow and Ask") { startFollowUp(chapterID, confirmedFollow: true) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            if let author = model.reel?.author {
                Text("You need to follow @\(author.handle) to ask a follow-up.")
            }
        }
        .task(id: reelID) {
            model.setForeground(scenePhase == .active)
            await model.load(id: reelID)
        }
        .sheet(item: $presentedSheet) { destination in
            switch destination {
            case let .comments(discussion):
                CommentsSheet(model: discussion)
            case let .share(request):
                ReelShareSheet(request: request) { request in
                    Task { await model.recordCompletedShare(request) }
                }
            }
        }
        .onChange(of: presentedSheet != nil || router.sheet != nil
            || model.followUpToConfirm != nil || model.checkingFollowUpID != nil
        ) { _, presented in
            model.setEngagementOverlayPresented(presented)
        }
        .onChange(of: scenePhase) { _, phase in
            model.setForeground(phase == .active)
        }
        .onDisappear { model.stop() }
    }

    private func startFollowUp(_ chapterID: UUID, confirmedFollow: Bool = false) {
        Task {
            if let sheet = await model.prepareFollowUp(
                chapterID: chapterID,
                profiles: dependencies.repository,
                confirmedFollow: confirmedFollow
            ), router.sheet == nil, presentedSheet == nil {
                router.sheet = sheet
            }
        }
    }

    private func playerView(_ reel: Reel, wide: Bool) -> some View {
        GeometryReader { bounds in
            ZStack(alignment: .bottomTrailing) {
                Color.black
                if let player = model.player {
                    FullScreenVideo(player: player)
                        .onChange(of: player.isMuted, initial: true) { _, muted in
                            if muted != model.isMuted { model.setMuted(muted) }
                        }
                } else if model.playbackError == nil {
                    ProgressView().tint(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if !wide {
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.13), .black.opacity(0.72)],
                        startPoint: UnitPoint(x: 0.5, y: 0.59), endPoint: .bottom
                    )
                    .allowsHitTesting(false)
                }
                HStack(alignment: .bottom, spacing: FiveQSpacing.small) {
                    if !wide {
                        authorOverlay(reel)
                    }
                    Spacer(minLength: 0)
                    FeedEngagementRail(
                        reel: reel,
                        isLikePending: model.isLikePending,
                        isMuted: model.isMuted,
                        toggleLike: { Task { await model.toggleLike() } },
                        openComments: {
                            presentedSheet = .comments(CommentsModel(
                                reelID: reel.id,
                                repository: dependencies.repository,
                                commentCount: reel.commentCount,
                                onCommentCountChange: { [model] in model.updateCommentCount($0, reelID: reel.id) }
                            ))
                        },
                        share: { presentedSheet = .share(ReelShareRequest(reel: reel)) },
                        toggleSound: { model.toggleSound() }
                    )
                    .controlSize(bounds.size.height < 670 ? .small : .regular)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 18)
                if let error = model.playbackError {
                    ScrollView {
                        PlaybackRetryView(message: error) { Task { await model.retryPlayback() } }
                            .frame(minHeight: bounds.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
            .clipped()
            .overlay(alignment: .trailing) {
                if wide { Divider().allowsHitTesting(false) }
            }
        }
    }

    private func authorOverlay(_ reel: Reel) -> some View {
        NavigationLink(value: FiveQRoute.profile(reel.author.id)) {
            HStack(spacing: 10) {
                FiveQAvatar(imageURL: reel.author.avatarURL, name: reel.author.displayName, size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(reel.author.displayName).font(.headline)
                    Text("@\(reel.author.handle)").font(.subheadline)
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open \(reel.author.displayName)'s profile")
    }

    private func details(_ reel: Reel, wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: FiveQSpacing.medium) {
            if wide {
                NavigationLink(value: FiveQRoute.profile(reel.author.id)) {
                    ProfileSummaryRow(profile: reel.author)
                }
                .buttonStyle(.plain)
            }
            if let message = model.message {
                FiveQInlineNotice(
                    message: message,
                    systemImage: "exclamationmark.circle",
                    tint: FiveQColor.danger
                )
            }
            HStack {
                Text("Questions")
                    .font(.title3.bold())
                    .accessibilityAddTraits(.isHeader)
                    .opacity(questionsAtTop ? 0 : 1)
                Spacer()
                Label(reel.uniqueViewCount.formatted(.number.notation(.compactName)), systemImage: "play.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(FiveQColor.secondary)
                    .accessibilityLabel("\(reel.uniqueViewCount) unique view\(reel.uniqueViewCount == 1 ? "" : "s")")
            }
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(reel.chapters.enumerated()), id: \.element.id) { index, chapter in
                    if index > 0 { Divider() }
                    HStack(alignment: .top, spacing: 12) {
                        Text("\(index + 1)")
                            .font(.subheadline.bold())
                            .foregroundStyle(FiveQColor.action)
                            .frame(minWidth: 30, minHeight: 30)
                            .background(FiveQColor.wash, in: .circle)
                        VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                            Text(chapter.questionText)
                                .font(.headline)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("Asked by @\(chapter.asker.handle) · \(Double(chapter.timelineStartMilliseconds) / 1_000, format: .number.precision(.fractionLength(1)))s")
                                .font(.caption)
                                .foregroundStyle(FiveQColor.secondary)
                            if let viewerProfileID, viewerProfileID != reel.author.id {
                                Button {
                                    startFollowUp(chapter.id)
                                } label: {
                                    HStack {
                                        Text("Ask a Follow-Up")
                                        if model.checkingFollowUpID == chapter.id {
                                            ProgressView().controlSize(.small)
                                        }
                                    }
                                    .frame(minHeight: 44)
                                }
                                .accessibilityLabel("Ask a Follow-Up")
                                .accessibilityValue(chapter.questionText)
                                .disabled(model.checkingFollowUpID != nil)
                                .buttonStyle(.borderless)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(FiveQColor.action)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fiveQCard()
        }
        .padding(wide ? FiveQSpacing.large : FiveQSpacing.medium)
        .foregroundStyle(FiveQColor.ink)
    }
}
