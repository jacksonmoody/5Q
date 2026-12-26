import CoreMedia
import FiveQData
import FiveQDomain
import FiveQMedia
import Foundation
import Testing
@testable import FiveQ

@MainActor
@Test("New comments by another member and a post racing the last page update the count once")
func concurrentCommentCounts() async throws {
    let reelID = UUID()
    let friend = ProfileSummary(id: UUID(), handle: "river", displayName: "River")
    let viewer = ProfileSummary(id: UUID(), handle: "avery", displayName: "Avery")
    let comments = (0 ... 3).map { index in
        ReelComment(
            id: UUID(), reelID: reelID, author: index < 2 ? friend : viewer,
            text: "Comment \(index)", createdAt: Date(timeIntervalSince1970: Double(index))
        )
    }
    let encoder = JSONEncoder()
    let api = EngagementResponses([
        try encoder.encode(CursorPage(items: Array(comments.prefix(2)), nextCursor: "more")),
        try encoder.encode(comments[2]),
        try encoder.encode(CursorPage(items: [comments[2]], nextCursor: nil)),
        try encoder.encode(comments[3])
    ])
    var counts: [Int] = []
    let model = CommentsModel(
        reelID: reelID, repository: RESTRepository(api: api), commentCount: 1,
        onCommentCountChange: { counts.append($0) }
    )
    await model.load()
    #expect(counts == [2])
    await api.beforeNextResponse { await model.loadMore() }
    _ = await model.send(comments[2].text)
    _ = await model.send(comments[3].text)
    #expect(model.comments == comments)
    #expect(counts == [2, 3, 4])
}

@MainActor
@Test("A partial page keeps the existing total when posting a comment")
func partialCommentCounts() async throws {
    let repository = InMemoryFiveQRepository()
    let page = try await repository.feed(cursor: nil, limit: 1)
    let reel = try #require(page.items.first)
    let comment = ReelComment(
        id: UUID(), reelID: reel.id, author: reel.author, text: "New reply", createdAt: .now
    )
    let encoder = JSONEncoder()
    let api = EngagementResponses([
        try encoder.encode(CursorPage(items: [comment], nextCursor: "more")),
        try encoder.encode(ReelComment(
            id: UUID(), reelID: reel.id, author: reel.author, text: "Posted", createdAt: .now
        ))
    ])
    var counts: [Int] = []
    let model = CommentsModel(
        reelID: reel.id, repository: RESTRepository(api: api), commentCount: 104,
        onCommentCountChange: { counts.append($0) }
    )
    await model.load()
    _ = await model.send("Posted")
    #expect(counts == [105])
}

@MainActor
@Test("Returning to the feed keeps the selected video until it leaves the viewer's feed")
func feedReturnRestoresVisibleVideo() async throws {
    let repository = InMemoryFiveQRepository()
    let page = try await repository.feed(cursor: nil, limit: 1)
    let first = try #require(page.items.first)
    let second = try videoByAnotherMember(first)
    let updated = second.updatingEngagement(likeCount: 9, viewerHasLiked: true)
    let encoder = JSONEncoder()
    let api = EngagementResponses([
        try encoder.encode(CursorPage(items: [first], nextCursor: "more")),
        try encoder.encode(CursorPage(items: [updated], nextCursor: nil)),
        Data(), // No playback session. Selection must still be restored.
        try encoder.encode(CursorPage(items: [first], nextCursor: nil))
    ])
    let model = FeedModel(
        repository: RESTRepository(api: api), engagement: repository,
        playback: PlaybackCoordinator(), soundPreference: PlaybackSoundPreference()
    )
    model.reels = [first, second]
    model.stop()
    await model.load(restoring: second.id)
    #expect(model.activeReelID == second.id)
    #expect(model.reels.last?.likeCount == 9)
    #expect(model.reels.last?.viewerHasLiked == true)
    model.stop()
    await model.load(restoring: second.id)
    #expect(model.activeReelID == first.id)
    #expect(model.reels.map(\.id) == [first.id])
    model.stop()
}

@MainActor
@Test("Heart and count follow taps immediately across feed and details while saves run in order")
func optimisticLikesAcrossScreens() async throws {
    let repository = InMemoryFiveQRepository()
    let page = try await repository.feed(cursor: nil, limit: 1)
    let reel = try videoByAnotherMember(#require(page.items.first))
    let api = EngagementResponses([
        try JSONEncoder().encode(ReelLikeResult(reelID: reel.id, liked: true, likeCount: 9)),
        try JSONEncoder().encode(ReelLikeResult(reelID: reel.id, liked: false, likeCount: 10))
    ])
    let likes = ReelLikes()
    let feed = FeedModel(
        repository: repository, engagement: RESTRepository(api: api), likes: likes,
        playback: PlaybackCoordinator(), soundPreference: PlaybackSoundPreference()
    )
    let detail = ReelDetailModel(
        repository: repository, engagement: RESTRepository(api: api), likes: likes,
        playback: PlaybackCoordinator(), soundPreference: PlaybackSoundPreference()
    )
    feed.reels = [reel]
    detail.reel = reel
    await api.beforeNextResponse {
        #expect(detail.reel?.viewerHasLiked == true)
        #expect(feed.reels.first?.likeCount == 1)
        await detail.toggleLike()
        #expect(feed.reels.first?.viewerHasLiked == false)
        #expect(detail.reel?.likeCount == 0)
        let sent = await api.methods
        #expect(sent == [.put])
        await api.beforeNextResponse {
            // The newer unlike stays visible while the server's first count arrives.
            #expect(detail.reel?.viewerHasLiked == false)
            #expect(feed.reels.first?.likeCount == 8)
        }
    }
    await feed.toggleLike(reelID: reel.id)
    let sent = await api.methods
    #expect(sent == [.put, .delete])
    #expect(feed.reels.first?.likeCount == 10)
    #expect(detail.reel?.likeCount == 10)
    #expect(!detail.isLikePending)
}

@MainActor
@Test("A failed unlike restores the latest confirmed like and preserves newer comments")
func queuedUnlikeRollsBack() async throws {
    let repository = InMemoryFiveQRepository()
    let page = try await repository.feed(cursor: nil, limit: 1)
    let reel = try videoByAnotherMember(#require(page.items.first))
    let api = EngagementResponses([
        try JSONEncoder().encode(ReelLikeResult(reelID: reel.id, liked: true, likeCount: 9)),
        Data() // Reject the queued unlike.
    ])
    let detail = ReelDetailModel(
        repository: repository, engagement: RESTRepository(api: api),
        playback: PlaybackCoordinator(), soundPreference: PlaybackSoundPreference()
    )
    detail.reel = reel
    await api.beforeNextResponse {
        await detail.toggleLike()
        detail.updateCommentCount(12, reelID: reel.id)
    }
    await detail.toggleLike()
    #expect(detail.reel?.likeCount == 9)
    #expect(detail.reel?.viewerHasLiked == true)
    #expect(detail.reel?.commentCount == 12)
    #expect(detail.message?.contains("could not be saved") == true)
    #expect(!detail.isLikePending)
}

@MainActor
@Test("A late feed refresh cannot overwrite a newer like and the next refresh updates its count")
func likeDuringFeedRefresh() async throws {
    let repository = InMemoryFiveQRepository()
    let page = try await repository.feed(cursor: nil, limit: 1)
    let reel = try videoByAnotherMember(#require(page.items.first))
    let newer = reel.updatingEngagement(likeCount: 20, viewerHasLiked: true)
    let api = EngagementResponses([
        try JSONEncoder().encode(CursorPage(items: [reel], nextCursor: nil)),
        try JSONEncoder().encode(ReelLikeResult(reelID: reel.id, liked: true, likeCount: 9)),
        Data(), // Playback is outside this test.
        try JSONEncoder().encode(CursorPage(items: [newer], nextCursor: nil)),
        Data()
    ])
    let model = FeedModel(
        repository: RESTRepository(api: api), engagement: RESTRepository(api: api),
        playback: PlaybackCoordinator(), soundPreference: PlaybackSoundPreference()
    )
    model.reels = [reel]
    await api.beforeNextResponse { await model.toggleLike(reelID: reel.id) }
    await model.load()
    #expect(model.reels.first?.viewerHasLiked == true)
    #expect(model.reels.first?.likeCount == 9)
    await model.load()
    #expect(model.reels.first?.likeCount == 20)
    model.stop()
}

@MainActor
@Test("Leaving a video while a like or share is pending preserves the next video's counters")
func lateDetailEngagementResponses() async throws {
    let repository = InMemoryFiveQRepository()
    let page = try await repository.feed(cursor: nil, limit: 1)
    let first = try #require(page.items.first)
    let second = try videoByAnotherMember(first)
    let encoder = JSONEncoder()
    let api = EngagementResponses([
        try encoder.encode(ReelLikeResult(reelID: first.id, liked: true, likeCount: 31)),
        try encoder.encode(ReelShareResult(reelID: first.id, shareCount: 90))
    ])
    let model = ReelDetailModel(
        repository: repository, engagement: RESTRepository(api: api),
        playback: PlaybackCoordinator(), soundPreference: PlaybackSoundPreference()
    )
    model.reel = first
    await api.beforeNextResponse {
        model.stop()
        model.reel = second
    }
    await model.toggleLike()
    #expect(model.reel == second)
    #expect(!model.isLikePending)
    model.reel = first
    await api.beforeNextResponse {
        model.stop()
        model.reel = second
    }
    await model.recordCompletedShare(ReelShareRequest(reel: first))
    model.updateCommentCount(98, reelID: first.id)
    #expect(model.reel == second)
    #expect(model.message == nil)
}

@MainActor
@Test("A shared video requires explicit follow approval and keeps its source chapter")
func followUpRequiresConsent() async throws {
    let profiles = InMemoryFiveQRepository()
    let page = try await profiles.feed(cursor: nil, limit: 1)
    let reel = try videoByAnotherMember(#require(page.items.first))
    let chapter = try #require(reel.chapters.first)
    let authorID = reel.author.id
    _ = try await profiles.setFollowing(profileID: authorID, following: false)
    // A local, unplayable URL keeps this details test independent of network and audio.
    let session = PlaybackSession(
        reelID: reel.id, mediaURL: URL(fileURLWithPath: "/dev/null"),
        expiresAt: Date.now.addingTimeInterval(3600), cookies: []
    )
    let client = try MockAPIClient(fixtures: [
        MockAPIFixture(for: APIRequest(
            method: .get, path: "/reels/\(reel.id.uuidString.lowercased())"
        ), response: reel),
        MockAPIFixture(for: APIRequest(method: .post, path: "/media/playback-session"), response: session)
    ])
    let model = ReelDetailModel(
        repository: RESTRepository(api: client), engagement: profiles,
        playback: PlaybackCoordinator(), soundPreference: PlaybackSoundPreference()
    )
    await model.load(id: reel.id)
    let initial = await model.prepareFollowUp(chapterID: chapter.id, profiles: profiles)
    #expect(initial == nil)
    #expect(model.followUpToConfirm == chapter.id)
    let author = try await profiles.profile(id: authorID)
    #expect(!author.isFollowedByViewer)

    let confirmed = await model.prepareFollowUp(
        chapterID: chapter.id, profiles: profiles, confirmedFollow: true
    )
    #expect(confirmed == .ask(recipient: reel.author, sourceChapterID: chapter.id))
    #expect(model.followUpToConfirm == nil)
    let subsequent = await model.prepareFollowUp(chapterID: chapter.id, profiles: profiles)
    #expect(subsequent == confirmed)
    model.stop()
    let afterLeaving = await model.prepareFollowUp(chapterID: chapter.id, profiles: profiles)
    #expect(afterLeaving == nil)
}

private func videoByAnotherMember(_ reel: Reel) throws -> Reel {
    let author = try #require(reel.chapters.first?.asker)
    return Reel(
        id: UUID(), author: author, chapters: reel.chapters, media: reel.media, likeCount: 0,
        commentCount: 0, uniqueViewCount: 0, shareCount: 0, viewerHasLiked: false, publishedAt: .now
    )
}

private actor EngagementResponses: APIClient {
    private var responses: [Data]
    private(set) var methods: [HTTPMethod] = []
    private var nextAction: (@MainActor @Sendable () async -> Void)?

    init(_ responses: [Data]) { self.responses = responses }

    func beforeNextResponse(_ action: @escaping @MainActor @Sendable () async -> Void) {
        nextAction = action
    }

    func send<Response>(_ request: APIRequest<Response>) async throws -> Response
        where Response: Decodable & Sendable
    {
        methods.append(request.key.method)
        guard !responses.isEmpty else { throw MockAPIClientError.missingFixture(request.key) }
        let response = responses.removeFirst()
        let action = nextAction
        nextAction = nil
        await action?()
        return try JSONDecoder().decode(Response.self, from: response)
    }
}

@MainActor
@Test("Playback follows the published question times on cards, answers, seeks and replay")
func currentQuestionFollowsPlayback() {
    let chapters = [0, 2_575, 8_321, 12_000, 17_450].enumerated().map { index, start in
        ReelChapter(
            id: UUID(), position: index + 1, questionID: UUID(),
            // Identical text from different askers must still change the overlay.
            questionText: index < 2 ? "Where are you?" : "Question \(index + 1)",
            asker: ProfileSummary(id: UUID(), handle: "asker\(index)", displayName: "Asker \(index)"),
            timelineStartMilliseconds: start, titleDurationMilliseconds: 1_000, answerDurationMilliseconds: 1_275,
            transitionDurationMilliseconds: 300, totalDurationMilliseconds: 2_575,
            theme: .light, transition: .crossfade, transitionAccentColor: .fiveQBlue
        )
    }
    for (time, number) in [(0, 1), (2_574, 1), (2_575, 2), (7_500, 2), (8_321, 3), (12_000, 4),
                           (17_450, 5), (22_000, 5), (9_100, 3), (0, 1)] {
        let current = PlayingQuestionTitle.chapter(in: chapters, at: .init(value: Int64(time), timescale: 1_000))
        #expect(current == chapters[number - 1])
    }
    #expect(PlayingQuestionTitle.chapter(in: chapters, at: .indefinite) == chapters.first)
    #expect(PlayingQuestionTitle.chapter(in: [], at: .zero) == nil)
}
