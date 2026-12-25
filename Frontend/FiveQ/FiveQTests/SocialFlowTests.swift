@preconcurrency import AVFoundation
import FiveQData
import FiveQDomain
import FiveQMedia
import Foundation
import Testing
@testable import FiveQ

@MainActor
@Test("Ask searches a pasted @handle and clears previous results for invalid input")
func askSearchHandles() async throws {
    let profiles = InMemoryFiveQRepository()
    let search = ProfileSearchModel(repository: profiles)
    await search.search(" \n@camera_friend  ")
    #expect(search.results.map(\.handle) == ["camera_friend"])
    await search.search(String(repeating: "a", count: 31))
    #expect(search.results.isEmpty)
    #expect(search.errorMessage == nil)
    await search.search("@")
    #expect(!search.isLoading)
    #expect(search.results.isEmpty)
}

@MainActor
@Test("Question input uses the trimmed Unicode scalar limit, as the API does")
func askQuestionUnicodeLimit() async {
    let model = QuestionComposerModel(
        recipientID: UUID(), sourceChapterID: nil, repository: InMemoryFiveQRepository()
    )
    model.text = " \n "
    #expect(!model.canSend)
    model.text = "  " + String(repeating: "👍🏽", count: 90) + "\n"
    #expect(model.length == FiveQLimits.maximumQuestionLength)
    #expect(model.canSend)
    model.text += "?"
    #expect(!model.canSend)
    let sent = await model.send()
    #expect(!sent)
    #expect(model.message == nil)
}

@MainActor
@Test("A follow-up preserves its chapter and mutation key through ambiguous responses and retry")
func askQuestionRetry() async throws {
    let recipient = ProfileSummary(id: UUID(), handle: "river", displayName: "River")
    let chapterID = UUID()
    let question = Question(
        id: UUID(),
        asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"),
        recipient: recipient, text: "What happened next?", state: .pending,
        sourceChapterID: chapterID, createdAt: .now, updatedAt: .now
    )
    let api = SocialFlowAPI([
        .failure(.transport("Timed out")),
        .failure(.transport("Timed out")),
        .success(try FiveQJSON.encoder().encode(question))
    ])
    let model = QuestionComposerModel(
        recipientID: recipient.id, sourceChapterID: chapterID, repository: RESTRepository(api: api)
    )
    model.text = question.text
    let sent = await model.send()
    #expect(!sent)
    #expect(model.message?.contains("try again") == true)
    #expect(model.text == question.text)
    model.text += "  "
    let retried = await model.send()
    #expect(retried)
    #expect(model.message == nil)
    let keys = await api.keys
    #expect(keys.count == 3)
    #expect(Set(keys).count == 1)
    let bodies = await api.bodies
    let sentInput = try FiveQJSON.decoder().decode(QuestionInput.self, from: #require(bodies.last))
    #expect(sentInput == QuestionInput(
        recipientID: recipient.id, text: question.text, sourceChapterID: chapterID
    ))
}

@MainActor
@Test("Only a follow restriction shows the follow prompt and edited questions use a new key")
func askQuestionFailureSpecificity() async throws {
    let detail = try JSONDecoder().decode(APIErrorDetail.self, from: Data("""
        {"code":"recipient_not_followed","message":"Follow first","retryable":false,"fieldErrors":{},"requestId":"test"}
        """.utf8))
    let api = SocialFlowAPI([
        .failure(.api(statusCode: 403, detail: detail)),
        .failure(.authenticationRequired)
    ])
    let model = QuestionComposerModel(
        recipientID: UUID(), sourceChapterID: nil, repository: RESTRepository(api: api)
    )
    model.text = "Which camera?"
    _ = await model.send()
    #expect(model.message?.hasPrefix("Follow") == true)
    model.text = "Which lens?"
    #expect(model.message == nil)
    _ = await model.send()
    #expect(model.message?.hasPrefix("Sign in") == true)
    let keys = await api.keys
    #expect(Set(keys).count == 2)
}

@MainActor
@Test("Declining a selected question removes it and cannot leave an empty draft")
func answerDeclinedQuestion() async throws {
    let dependencies = try AppDependencies.mock()
    let creator = CreatorModel(draftID: nil, dependencies: dependencies)
    await creator.load()
    let question = try #require(creator.availableQuestions.first)
    creator.toggle(question)
    #expect(creator.canCreateChapters)
    await creator.decline(question)
    #expect(creator.decliningQuestionIDs.isEmpty)
    #expect(creator.selectedQuestionIDs.isEmpty)
    #expect(!creator.createChapters())
    #expect(try dependencies.persistence.recipes().isEmpty)
    await creator.refresh()
    #expect(!creator.availableQuestions.contains { $0.id == question.id })
}

@MainActor
@Test("Posting while paging comments preserves order, handles a failed page, and avoids duplicates")
func commentPagingAfterPost() async throws {
    let reelID = UUID()
    let author = ProfileSummary(id: UUID(), handle: "river", displayName: "River")
    let comments = (0 ... 3).map { index in
        ReelComment(
            id: UUID(), reelID: reelID, author: author, text: "Reply \(index)",
            createdAt: Date(timeIntervalSince1970: Double(index))
        )
    }
    let encoder = FiveQJSON.encoder()
    let api = SocialFlowAPI([
        .failure(.transport("Offline")),
        .success(try encoder.encode(CursorPage(items: [comments[0]], nextCursor: "one"))),
        .success(try encoder.encode(comments[3])),
        .failure(.transport("Offline")),
        .success(try encoder.encode(CursorPage(items: [comments[1]], nextCursor: "two"))),
        .success(try encoder.encode(CursorPage(items: [comments[2], comments[3]], nextCursor: nil)))
    ])
    let model = CommentsModel(reelID: reelID, repository: RESTRepository(api: api))
    await model.load()
    #expect(model.loadError != nil)
    #expect(!model.hasLoaded)
    await model.load()
    #expect(model.hasLoaded)
    #expect(model.loadError == nil)
    let posted = await model.send(" \(comments[3].text)\n")
    #expect(posted == comments[3])
    await model.loadMore()
    #expect(model.loadError != nil)
    #expect(model.nextCursor == "one")
    #expect(model.comments == [comments[0], comments[3]])
    await model.loadMore()
    #expect(model.loadError == nil)
    #expect(model.nextCursor == "two")
    await model.loadMore()
    #expect(model.comments == comments)
    #expect(model.nextCursor == nil)
}

@MainActor
@Test("Likes, unlikes and completed shares agree with the stored video counts")
func engagementCounts() async throws {
    let dependencies = try AppDependencies.mock()
    let repository = dependencies.repository
    let feed = try await repository.feed(cursor: nil, limit: 1)
    let reel = try #require(feed.items.first)
    let model = FeedModel(
        repository: repository, engagement: repository, playback: dependencies.playback,
        soundPreference: dependencies.soundPreference
    )
    model.reels = [reel]
    await model.toggleLike(reelID: reel.id)
    #expect(model.reels.first?.likeCount == reel.likeCount + 1)
    #expect(model.reels.first?.viewerHasLiked == true)
    await model.toggleLike(reelID: reel.id)
    let key = UUID()
    await model.recordCompletedShare(reelID: reel.id, idempotencyKey: key)
    await model.recordCompletedShare(reelID: reel.id, idempotencyKey: key)
    let updated = try await repository.reel(id: reel.id)
    #expect(updated.likeCount == reel.likeCount)
    #expect(!updated.viewerHasLiked)
    #expect(updated.shareCount == reel.shareCount + 1)
    #expect(model.reels.first?.shareCount == updated.shareCount)
}

@MainActor
@Test("Home distinguishes a pending first request from an empty feed and keeps empty content on refresh")
func homeEmptyFeedRefresh() async throws {
    let dependencies = try AppDependencies.mock()
    let empty = try FiveQJSON.encoder().encode(CursorPage<Reel>(items: [], nextCursor: nil))
    let api = SocialFlowAPI([.failure(.transport("Offline")), .success(empty), .success(empty)])
    let repository = RESTRepository(api: api)
    let model = FeedModel(
        repository: repository, engagement: repository,
        playback: dependencies.playback, soundPreference: dependencies.soundPreference
    )
    #expect(!model.hasLoaded)
    await model.load()
    #expect(!model.hasLoaded)
    #expect(model.message != nil)
    await model.load()
    #expect(model.message == nil)
    #expect(model.hasLoaded && model.reels.isEmpty)
    model.stop()
    await api.beforeNextResponse {
        await MainActor.run {
            #expect(model.isLoading)
            #expect(model.hasLoaded && model.reels.isEmpty)
        }
    }
    await model.load()
    #expect(!model.isLoading)
    #expect(model.hasLoaded)
}

@MainActor
@Test("Starting playback on the last row does not discard an in-flight feed page")
func feedPageWhileChangingPlayback() async throws {
    let dependencies = try AppDependencies.mock()
    let firstPage = try await dependencies.repository.feed(cursor: nil, limit: 1)
    let first = try #require(firstPage.items.first)
    func anotherReel() -> Reel {
        Reel(
            id: UUID(), author: first.author, chapters: first.chapters, media: first.media,
            likeCount: 0, commentCount: 0, uniqueViewCount: 0, shareCount: 0,
            viewerHasLiked: false, publishedAt: .now
        )
    }
    let second = anotherReel()
    let third = anotherReel()
    let encoder = FiveQJSON.encoder()
    let api = SocialFlowAPI([
        .success(try encoder.encode(CursorPage(items: [first, second], nextCursor: "page-two"))),
        .failure(.transport("No playback fixture")),
        .success(try encoder.encode(CursorPage(items: [third], nextCursor: nil))),
        .failure(.transport("No playback fixture"))
    ])
    let repository = RESTRepository(api: api)
    let model = FeedModel(
        repository: repository, engagement: repository,
        playback: dependencies.playback, soundPreference: dependencies.soundPreference
    )
    await model.load()
    await api.beforeNextResponse { await model.present(second) }
    await model.loadMoreIfNeeded(after: second)
    #expect(model.activeReelID == second.id)
    #expect(model.reels.map(\.id) == [first.id, second.id, third.id])
    #expect(!model.isLoadingMore)
}

#if DEBUG && targetEnvironment(simulator)
@MainActor
@Test("A single video can recover in place from a rejected playback session")
func retrySingleVideoPlayback() async throws {
    let movie = try #require(Bundle(for: PlaybackFixture.self)
        .url(forResource: "FiveQSample", withExtension: "mp4"))
    let repository = InMemoryFiveQRepository(previewMovie: movie)
    let page = try await repository.feed(cursor: nil, limit: 1)
    let reel = try #require(page.items.first)
    let playback = PlaybackCoordinator(previewMovie: movie)
    let preference = try AppDependencies.mock().soundPreference

    let feed = FeedModel(
        repository: PlaybackFixture(repository), engagement: repository,
        playback: playback, soundPreference: preference
    )
    feed.setForeground(false)
    await feed.load()
    #expect(feed.player == nil)
    #expect(feed.playbackError != nil)
    await feed.retryPlayback()
    #expect(feed.activeReelID == reel.id)
    #expect(feed.playbackError == nil)
    #expect(feed.player != nil)
    // Foregrounding must not undo a pause requested while the app was inactive.
    #expect(playback.intendsToPlay)
    playback.pause()
    playback.setForegroundPlayback(true)
    playback.resumeIfNeeded()
    #expect(!playback.intendsToPlay)

    let detail = ReelDetailModel(
        repository: PlaybackFixture(repository), engagement: repository,
        playback: playback.makeIndependentCoordinator(), soundPreference: preference
    )
    detail.setForeground(false)
    await detail.load(id: reel.id)
    #expect(detail.player == nil)
    #expect(detail.playbackError != nil)
    await detail.retryPlayback()
    #expect(detail.reel?.id == reel.id)
    #expect(detail.playbackError == nil)
    #expect(detail.player != nil)
    // Navigation may install the detail item before the feed disappears.
    #expect(feed.player !== detail.player)
    feed.stop()
    #expect(detail.player?.currentItem != nil)
    detail.stop()
}

private actor PlaybackFixture: ReelRepository {
    private let repository: InMemoryFiveQRepository
    private var firstRequest = true

    init(_ repository: InMemoryFiveQRepository) { self.repository = repository }

    func playbackSession(reelID: UUID) async throws -> PlaybackSession {
        if firstRequest {
            firstRequest = false
            // This session is unexpired but invalid. Retrying must get a new one.
            return PlaybackSession(
                reelID: reelID, mediaURL: URL(string: "https://example.invalid/video.mp4")!,
                expiresAt: .now.addingTimeInterval(3_600), cookies: []
            )
        }
        return try await repository.playbackSession(reelID: reelID)
    }

    func reel(id: UUID) async throws -> Reel { try await repository.reel(id: id) }
    func feed(cursor: String?, limit: Int) async throws -> CursorPage<Reel> {
        try await repository.feed(cursor: cursor, limit: limit)
    }
    func reels(profileID: UUID, cursor: String?, limit: Int) async throws -> CursorPage<Reel> {
        try await repository.reels(profileID: profileID, cursor: cursor, limit: limit)
    }
}
#endif

private actor SocialFlowAPI: APIClient {
    private var responses: [Result<Data, APITransportError>]
    private var beforeResponse: (@Sendable () async -> Void)?
    private(set) var keys: [String] = []
    private(set) var bodies: [Data] = []

    init(_ responses: [Result<Data, APITransportError>]) {
        self.responses = responses
    }

    func beforeNextResponse(_ action: @escaping @Sendable () async -> Void) {
        beforeResponse = action
    }

    func send<Response>(_ request: APIRequest<Response>) async throws -> Response
        where Response: Decodable & Sendable
    {
        if let key = request.headers["Idempotency-Key"] { keys.append(key) }
        if let body = request.body { bodies.append(body) }
        guard !responses.isEmpty else { throw MockAPIClientError.missingFixture(request.key) }
        let data = try responses.removeFirst().get()
        if let beforeResponse {
            self.beforeResponse = nil
            await beforeResponse()
        }
        return try FiveQJSON.decoder().decode(Response.self, from: data)
    }
}
