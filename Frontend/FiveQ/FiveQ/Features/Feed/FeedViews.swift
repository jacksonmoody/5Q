@preconcurrency import AVFoundation
import FiveQDesign
import FiveQDomain
import FiveQMedia
import Observation
import SwiftUI

@MainActor
@Observable
final class FeedModel {
    private var feedItems: [Reel] = []
    var reels: [Reel] {
        get { likes.applying(to: feedItems) }
        set { feedItems = newValue }
    }
    var activeReelID: UUID?
    var player: AVPlayer?
    var isLoading = false
    private(set) var hasLoaded = false
    var isLoadingMore = false
    var pendingLikeReelIDs: Set<UUID> { likes.pendingIDs }
    private(set) var playbackError: String?
    var isMuted: Bool { soundPreference.isMuted }
    var message: String?

    private let repository: any ReelRepository
    private let engagement: any EngagementRepository
    private let likes: ReelLikes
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
        likes: ReelLikes = ReelLikes(),
        playback: PlaybackCoordinator,
        soundPreference: PlaybackSoundPreference
    ) {
        self.repository = repository
        self.engagement = engagement
        self.likes = likes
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
            let previousIndex = feedItems.firstIndex { $0.id == reelID }
            let limit = (previousIndex ?? 0) < 20 ? 20 : 50
            let likesRequest = likes.nextRevision()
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
            for reel in refreshed { likes.refresh(reel, requestedAt: likesRequest) }
            feedItems = refreshed
            hasLoaded = true
            nextCursor = page.nextCursor
            message = nil
            if let target = refreshed.first(where: { $0.id == reelID }) ?? refreshed.first {
                await present(target)
            } else {
                stop()
            }
        } catch {
            guard !Task.isCancelled, presentationGeneration == generation else { return }
            if activeReelID == nil {
                feedItems = []
                nextCursor = nil
            }
            message = "The feed could not be loaded. Please try again later."
        }
    }

    func loadMoreIfNeeded(after reel: Reel) async {
        guard reel.id == feedItems.last?.id,
              let cursor = nextCursor,
              !isLoading, !isLoadingMore
        else { return }
        // Scrolling changes the playback generation, but not the feed's cursor.
        let generation = feedGeneration
        pageFailed = false
        isLoadingMore = true
        defer { if generation == feedGeneration { isLoadingMore = false } }
        do {
            let likesRequest = likes.nextRevision()
            let page = try await repository.feed(cursor: cursor, limit: 20)
            guard !Task.isCancelled, feedGeneration == generation else { return }
            var knownIDs = Set(feedItems.map(\.id))
            let additions = page.items.filter { knownIDs.insert($0.id).inserted }
            for reel in additions { likes.refresh(reel, requestedAt: likesRequest) }
            feedItems.append(contentsOf: additions)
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

        if let index = feedItems.firstIndex(where: { $0.id == reel.id }), feedItems.indices.contains(index + 1) {
            do {
                let adjacent = feedItems[index + 1]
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
              let reel = feedItems.first(where: { $0.id == activeReelID }) else { return }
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
        guard let reel = feedItems.first(where: { $0.id == reelID }) else { return }
        message = nil
        do {
            try await likes.toggle(reel, using: engagement)
        } catch is CancellationError {
            return
        } catch {
            guard feedItems.contains(where: { $0.id == reelID }) else { return }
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

    func togglePlayback() {
        playback.togglePlayback()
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

    private func updateReel(_ reelID: UUID, transform: (Reel) -> Reel) {
        guard let index = feedItems.firstIndex(where: { $0.id == reelID }) else { return }
        feedItems[index] = transform(feedItems[index])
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
            likes: dependencies.likes,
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
                GeometryReader { viewport in
                    let pageWidth = viewport.size.width
                        + viewport.safeAreaInsets.leading + viewport.safeAreaInsets.trailing
                    let pageHeight = viewport.size.height
                        + viewport.safeAreaInsets.top + viewport.safeAreaInsets.bottom
                    // Both axes expand on the inner display. A rotated phone still
                    // needs the compact feed, even when its width exceeds 600.
                    let splitWidth = min(pageWidth, pageHeight) >= 600
                        ? ReelDetailPlayer.columnWidth(availableWidth: viewport.size.width, height: pageHeight)
                        : nil
                    ZStack(alignment: .top) {
                        ScrollView(.vertical) {
                            LazyVStack(spacing: 0) {
                                ForEach(model.reels) { reel in
                                    ReelPage(
                                        reel: reel,
                                        player: model.activeReelID == reel.id ? model.player : nil,
                                        playbackError: model.activeReelID == reel.id ? model.playbackError : nil,
                                        retryPlayback: { Task { await model.retryPlayback() } },
                                        engagement: dependencies.repository,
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
                                        togglePlayback: model.togglePlayback,
                                        controlsInsets: viewport.safeAreaInsets,
                                        compactActions: pageHeight < 760 && pageWidth < pageHeight,
                                        splitWidth: splitWidth,
                                        viewerProfileID: dependencies.persistence.ownerProfileID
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
                                .frame(width: splitWidth)
                                .frame(maxWidth: .infinity, alignment: splitWidth == nil ? .center : .leading)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                }
                // The keyboard belongs to the presented composer. Keep
                // page height, scroll position and video framing stable.
                .ignoresSafeArea(.keyboard, edges: .bottom)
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
        .onChange(of: router.sheet != nil) { _, presented in
            model.setEngagementOverlayPresented(presented)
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

struct PublishedVideo: View {
    let player: AVPlayer
    let togglePlayback: () -> Void
    var gravity: AVLayerVideoGravity = .resizeAspectFill
    var identifier = "video.playback"

    var body: some View {
        let paused = player.timeControlStatus == .paused
        PlayerSurface(player: player, gravity: gravity)
            .overlay {
                if paused {
                    Image(systemName: "play.fill")
                        .font(.title)
                        .foregroundStyle(.white)
                        .padding(18)
                        .background(.black.opacity(0.36), in: .circle)
                }
            }
            .contentShape(.rect)
            .onTapGesture(perform: togglePlayback)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(paused ? "Play video" : "Pause video")
            .accessibilityIdentifier(identifier)
            .accessibilityAction { togglePlayback() }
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
    let isMuted: Bool
    let toggleLike: () -> Void
    let commentCountChanged: @MainActor (Int) -> Void
    let completedShare: @MainActor (ReelShareRequest) -> Void
    let toggleSound: () -> Void
    let engagementPresentationChanged: (Bool) -> Void
    let openProfile: () -> Void
    let openReel: () -> Void
    let togglePlayback: () -> Void
    var controlsInsets = EdgeInsets()
    var compactActions = false
    var splitWidth: CGFloat?
    var viewerProfileID: UUID?

    @State private var presentedSheet: EngagementSheetDestination?
    @Environment(TabRouter.self) private var router

    var body: some View {
        ZStack {
            if let splitWidth {
                HStack(spacing: 0) {
                    ReelDetailPlayer(
                        reel: reel, player: player, wide: true,
                        playbackError: playbackError, retryPlayback: retryPlayback,
                        togglePlayback: togglePlayback, rail: engagementRail
                    )
                    .frame(width: splitWidth)
                    detailColumn
                        .padding(.trailing, controlsInsets.trailing)
                        .padding(.top, controlsInsets.top)
                        .padding(.bottom, controlsInsets.bottom)
                }
                .background(FiveQColor.canvas)
            } else {
                immersiveVideo
            }
        }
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

    private var detailColumn: some View {
        let details = ReelQuestions(
            reel: reel,
            viewerProfileID: viewerProfileID,
            wide: true,
            player: player,
            openProfile: openProfile,
            startFollowUp: { chapterID in
                // The Home endpoint only returns authors the viewer follows.
                router.sheet = .ask(recipient: reel.author, sourceChapterID: chapterID)
            }
        )
        // A second vertical scroller would swallow feed swipes on the right.
        // Only let this column scroll for long questions or large text.
        return ViewThatFits(in: .vertical) {
            details.fixedSize(horizontal: false, vertical: true)
            ScrollView { details }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("feed.detail.\(reel.id.uuidString)")
    }

    private var engagementRail: FeedEngagementRail {
        FeedEngagementRail(
            reel: reel,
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
    }

    private var immersiveVideo: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            if let player {
                PublishedVideo(player: player, togglePlayback: togglePlayback)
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
            .ignoresSafeArea(.container)
            .allowsHitTesting(false)
            HStack(alignment: .bottom, spacing: FiveQSpacing.medium) {
                VStack(alignment: .leading, spacing: 10) {
                    Button(action: openProfile) {
                        FeedAuthorLabel(author: reel.author)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open \(reel.author.displayName)'s profile")
                    PlayingQuestionTitle(chapters: reel.chapters, player: player)
                        .font(.title2.weight(.bold))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(action: openReel) {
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
                        }
                        .font(.caption)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("video.details")
                    .accessibilityHint("Shows questions and lets you ask a follow-up")
                    .padding(.vertical, -10)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                engagementRail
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
    }
}

@MainActor
struct ProfileReelPlayerView: View {
    let reelID: UUID
    let dependencies: AppDependencies

    @State private var model: ReelDetailModel
    @Environment(\.dismiss) private var dismiss
    @Environment(TabRouter.self) private var router
    @Environment(\.scenePhase) private var scenePhase

    init(reelID: UUID, dependencies: AppDependencies) {
        self.reelID = reelID
        self.dependencies = dependencies
        _model = State(initialValue: ReelDetailModel(
            repository: dependencies.repository,
            engagement: dependencies.repository,
            likes: dependencies.likes,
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
                    openReel: {
                        dismiss()
                        router.navigate(to: .reel(reel.id))
                    },
                    togglePlayback: model.togglePlayback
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
    private var loadedReel: Reel?
    var reel: Reel? {
        get { loadedReel.map { likes.applying(to: $0) } }
        set { loadedReel = newValue }
    }
    var player: AVPlayer?
    private(set) var playbackError: String?
    var isLikePending: Bool { loadedReel.map { likes.pendingIDs.contains($0.id) } ?? false }
    private(set) var checkingFollowUpID: UUID?
    var followUpToConfirm: UUID?
    var isMuted: Bool { soundPreference.isMuted }
    var message: String?
    private let repository: any ReelRepository
    private let engagement: any EngagementRepository
    private let likes: ReelLikes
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
        likes: ReelLikes = ReelLikes(),
        playback: PlaybackCoordinator,
        soundPreference: PlaybackSoundPreference
    ) {
        self.repository = repository
        self.engagement = engagement
        self.likes = likes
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
            let likesRequest = likes.nextRevision()
            async let loadedReel = repository.reel(id: id)
            async let loadedSession = repository.playbackSession(reelID: id)
            let (reel, session) = try await (loadedReel, loadedSession)
            guard presentationGeneration == generation, reelID == id else { return }
            guard reel.id == id, session.reelID == id else { throw EngagementResponseError.mismatchedReel }
            likes.refresh(reel, requestedAt: likesRequest)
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
        guard let reel else { return }
        let generation = presentationGeneration
        message = nil
        do {
            try await likes.toggle(reel, using: engagement)
        } catch is CancellationError {
            return
        } catch {
            guard generation == presentationGeneration, self.reel?.id == reel.id else { return }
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

    func togglePlayback() {
        playback.togglePlayback()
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
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(TabRouter.self) private var router
    @Environment(\.scenePhase) private var scenePhase

    init(reelID: UUID, viewerProfileID: UUID?, dependencies: AppDependencies) {
        self.reelID = reelID
        self.viewerProfileID = viewerProfileID
        self.dependencies = dependencies
        _model = State(initialValue: ReelDetailModel(
            repository: dependencies.repository,
            engagement: dependencies.repository,
            likes: dependencies.likes,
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
                            .frame(width: ReelDetailPlayer.columnWidth(
                                availableWidth: space.size.width,
                                height: height + space.safeAreaInsets.bottom
                            ))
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
                    .scrollPosition($scrollPosition)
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
        ReelDetailPlayer(
            reel: reel, player: model.player, wide: wide,
            playbackError: model.playbackError,
            retryPlayback: { Task { await model.retryPlayback() } },
            togglePlayback: model.togglePlayback,
            rail: FeedEngagementRail(
                reel: reel,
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
        )
    }

    private func details(_ reel: Reel, wide: Bool) -> some View {
        ReelQuestions(
            reel: reel, viewerProfileID: viewerProfileID, wide: wide,
            player: model.player,
            didSeek: {
                guard !wide else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                    scrollPosition.scrollTo(edge: .top)
                }
            },
            questionsAtTop: questionsAtTop, message: model.message,
            checkingFollowUpID: model.checkingFollowUpID,
            openProfile: { router.navigate(to: .profile(reel.author.id)) },
            startFollowUp: { startFollowUp($0) }
        )
    }
}

private struct ReelDetailPlayer: View {
    let reel: Reel
    let player: AVPlayer?
    let wide: Bool
    let playbackError: String?
    let retryPlayback: () -> Void
    let togglePlayback: () -> Void
    let rail: FeedEngagementRail

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static func columnWidth(availableWidth: CGFloat, height: CGFloat) -> CGFloat {
        min(availableWidth * 0.48, height * 9 / 16)
    }

    var body: some View {
        GeometryReader { bounds in
            ZStack(alignment: .bottomTrailing) {
                Color.black
                if let player {
                    PublishedVideo(
                        player: player,
                        togglePlayback: togglePlayback,
                        gravity: wide ? .resizeAspect : .resizeAspectFill
                    )
                    .onChange(of: player.isMuted, initial: true) { _, muted in
                        if muted != rail.isMuted { rail.toggleSound() }
                    }
                } else if playbackError == nil {
                    ProgressView().tint(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if !wide || !reel.chapters.isEmpty {
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.13), .black.opacity(0.72)],
                        startPoint: UnitPoint(x: 0.5, y: 0.59), endPoint: .bottom
                    )
                    .allowsHitTesting(false)
                }
                HStack(alignment: .bottom, spacing: FiveQSpacing.small) {
                    VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                        if !wide { authorOverlay(reel) }
                        if !reel.chapters.isEmpty {
                            PlayingQuestionTitle(chapters: reel.chapters, player: player)
                                .font(.headline)
                                .foregroundStyle(.white)
                                .lineLimit(3)
                                .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                        }
                    }
                    Spacer(minLength: 0)
                    rail
                        .controlSize(bounds.size.height < 670 ? .small : .regular)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 18)
                if let error = playbackError {
                    ScrollView {
                        PlaybackRetryView(message: error, retry: retryPlayback)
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
}

private struct ReelQuestions: View {
    let reel: Reel
    let viewerProfileID: UUID?
    let wide: Bool
    let player: AVPlayer?
    var didSeek: () -> Void = {}
    var questionsAtTop = false
    var message: String?
    var checkingFollowUpID: UUID?
    let openProfile: () -> Void
    let startFollowUp: (UUID) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    // Leave room for all five questions and a full-size follow-up target.
    private var inlineFollowUp: Bool {
        wide && reel.chapters.count > 3 && !dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FiveQSpacing.medium) {
            if wide {
                Button(action: openProfile) {
                    ProfileSummaryRow(profile: reel.author)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(reel.author.displayName)'s profile")
            }
            if let message {
                FiveQInlineNotice(
                    message: message,
                    systemImage: "exclamationmark.circle",
                    tint: FiveQColor.danger
                )
            }
            Text("Questions")
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
                .opacity(questionsAtTop ? 0 : 1)
            VStack(alignment: .leading, spacing: inlineFollowUp ? FiveQSpacing.small : 14) {
                ForEach(Array(reel.chapters.enumerated()), id: \.element.id) { index, chapter in
                    if index > 0 { Divider() }
                    questionRow(chapter, number: index + 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fiveQCard()
        }
        .padding(wide ? FiveQSpacing.large : FiveQSpacing.medium)
        .foregroundStyle(FiveQColor.ink)
    }

    private func questionRow(_ chapter: ReelChapter, number: Int) -> some View {
        let layout = inlineFollowUp
            ? AnyLayout(HStackLayout(spacing: FiveQSpacing.small))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: FiveQSpacing.small))
        return layout {
            Button {
                chapter.seek(on: player)
                didSeek()
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    Text("\(number)")
                        .font(.subheadline.bold())
                        .foregroundStyle(FiveQColor.action)
                        .frame(minWidth: 30, minHeight: 30)
                        .background(FiveQColor.wash, in: .circle)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(chapter.questionText)
                            .font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Asked by @\(chapter.asker.handle) · \(chapter.startTime.seconds, format: .number.precision(.fractionLength(1)))s")
                            .font(.caption)
                            .foregroundStyle(FiveQColor.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(player == nil)
            .accessibilityIdentifier("video.question.\(number)")
            .accessibilityHint("Jumps to this question in the video")

            if let viewerProfileID, viewerProfileID != reel.author.id {
                Button {
                    startFollowUp(chapter.id)
                } label: {
                    HStack {
                        Text("Ask a Follow-Up")
                        if checkingFollowUpID == chapter.id {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .frame(minHeight: 44)
                }
                .accessibilityLabel("Ask a Follow-Up")
                .accessibilityValue(chapter.questionText)
                .disabled(checkingFollowUpID != nil)
                .buttonStyle(.borderless)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(FiveQColor.action)
                .fixedSize(horizontal: inlineFollowUp, vertical: true)
                .padding(.leading, inlineFollowUp ? 0 : 42)
            }
        }
    }
}
