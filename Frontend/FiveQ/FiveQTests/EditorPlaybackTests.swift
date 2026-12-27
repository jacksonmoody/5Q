@preconcurrency import AVFoundation
import FiveQData
import FiveQDomain
import FiveQMedia
import Foundation
import Testing
@testable import FiveQ

private final class TimelineTestBundle {}

@MainActor
private func importedDraft(in dependencies: AppDependencies) async throws -> (EditRecipe, URL) {
    let sample = try #require(Bundle(for: TimelineTestBundle.self).url(forResource: "FiveQSample", withExtension: "mp4"))
    let imported = try await dependencies.videoImporter.importVideo(from: sample)
    let chapter = EditChapter(
        questionID: UUID(), questionText: "Where is this?",
        asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"),
        clip: ClipEdit(source: imported.reference, trimEndMilliseconds: 2_000)
    )
    let source = dependencies.persistence.mediaRoot.appending(path: imported.reference.relativePath)
    return (EditRecipe(chapters: [chapter]), source)
}

@MainActor
@Test("Editor, pending playback and publishing share one exact composition per account and edit")
func draftCompositionReuse() async throws {
    let dependencies = try AppDependencies.mock()
    let store = dependencies.persistence
    let (draft, source) = try await importedDraft(in: dependencies)
    defer { try? FileManager.default.removeItem(at: source) }
    var recipe = draft
    let chapter = recipe.chapters[0]
    try store.save(recipe: recipe)
    let job = try store.createPublishJob(recipeID: recipe.id)
    let publisher = PublishCoordinator(dependencies: dependencies, job: job)
    let cache = publisher.compositions
    let first = try cache.prepare(recipe: recipe)
    recipe.updatedAt = .now
    let joined = try cache.prepare(recipe: recipe, forPublish: true)
    #expect(first == joined)
    var stale = recipe
    stale.chapters[0].clip?.filter = .vivid
    #expect(throws: CancellationError.self) {
        _ = try cache.prepare(recipe: stale)
    }
    let built = try await cache.build(recipe: recipe)
    let preview = try await publisher.localPreview(for: recipe)
    #expect(preview === built)
    #expect(built.timeline.durationMilliseconds == recipe.renderedDurationMilliseconds)
    cache.finishPublishing()

    recipe.chapters[0].coverFrameMilliseconds = 250
    let cover = try await cache.build(recipe: recipe)
    #expect(cover !== built)
    #expect(cover.coverFrameMillisecondsByChapter[chapter.id] == chapter.titleCardDurationMilliseconds + 250)
    recipe.chapters[0].clip?.filter = .vivid
    let filtered = try await cache.build(recipe: recipe)
    #expect(filtered !== cover)
    let legacy = try await cache.build(recipe: recipe, includeEndCard: false)
    #expect(legacy !== filtered)
    let chapterOnly = recipe.renderedDurationMilliseconds - FiveQLimits.endCardDurationMilliseconds
    #expect(legacy.timeline.durationMilliseconds == chapterOnly)

    let pending = try cache.prepare(recipe: recipe)
    cache.cancel()
    #expect(pending.isCancelled)
    let retry = try cache.prepare(recipe: recipe)
    #expect(retry != pending)
    _ = try await cache.build(recipe: recipe)
    store.endSession()
    #expect(throws: LocalPersistenceController.AccessError.self) {
        _ = try cache.prepare(recipe: recipe)
    }
}

private actor PendingAuthorization: APIClient {
    let reply: MockAPIClient
    let gate: AsyncStream<Void>

    init(reply: MockAPIClient, gate: AsyncStream<Void>) {
        self.reply = reply
        self.gate = gate
    }

    func send<Response: Decodable & Sendable>(_ request: APIRequest<Response>) async throws -> Response {
        let response = try await reply.send(request)
        for await _ in gate { break }
        return response
    }
}

@MainActor
@Test("Local preparation overlaps authorization and an already committed video skips the render and upload")
func prepareDuringPublishAuthorization() async throws {
    let dependencies = try AppDependencies.mock()
    let (recipe, source) = try await importedDraft(in: dependencies)
    defer { try? FileManager.default.removeItem(at: source) }
    let attempt = PublishAttempt(
        id: UUID(), state: .succeeded,
        chapters: [PublishChapterManifest(position: 1, chapter: recipe.chapters[0])],
        endCardDurationMilliseconds: FiveQLimits.endCardDurationMilliseconds,
        leaseExpiresAt: .now.addingTimeInterval(300), reelID: UUID(), createdAt: .now, updatedAt: .now
    )
    let create = APIRequest<PublishAttempt>(method: .post, path: "/reel-publish-attempts")
    let reply = try MockAPIClient(fixtures: [MockAPIFixture(for: create, response: attempt)])
    let (gate, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    let api = PendingAuthorization(reply: reply, gate: gate)
    let publisher = PublishCoordinator(dependencies: dependencies, repository: RESTRepository(api: api))
    publisher.publish(recipe: recipe)
    try await waitForTimeline { publisher.currentJob?.isPreparing == true }
    let job = try #require(publisher.currentJob)
    // The edit is already reserved by the publication, even though the
    // request is still blocked and there is no editor preview to reuse.
    #expect(throws: CancellationError.self) {
        _ = try publisher.compositions.prepare(recipe: recipe, includeEndCard: false)
    }
    let local = try await publisher.localPreview(for: recipe)
    #expect(local.timeline.durationMilliseconds == recipe.renderedDurationMilliseconds)
    #expect(job.stage == .draft)
    #expect(job.attemptID == nil)
    release.finish()
    try await waitForTimeline { !publisher.isPreparing }
    #expect(job.stage == .succeeded)
    #expect(job.publishedReelID == attempt.reelID)
    #expect(job.renderedRelativePath == nil)
    #expect(await reply.recordedRequests() == [create.key])
}

@MainActor
@Test("Pending playback of an older retry honors the original ending")
func retryPreviewRespectsLegacyEnding() async throws {
    let dependencies = try AppDependencies.mock()
    let (recipe, source) = try await importedDraft(in: dependencies)
    defer { try? FileManager.default.removeItem(at: source) }
    let attempt = PublishAttempt(
        id: UUID(), state: .validating,
        chapters: [PublishChapterManifest(position: 1, chapter: recipe.chapters[0])],
        leaseExpiresAt: .now.addingTimeInterval(300), createdAt: .now, updatedAt: .now
    )
    let check = APIRequest<PublishAttempt>(
        method: .get, path: "/reel-publish-attempts/\(attempt.id.uuidString.lowercased())"
    )
    let reply = try MockAPIClient(fixtures: [MockAPIFixture(for: check, response: attempt)])
    let (gate, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    let api = PendingAuthorization(reply: reply, gate: gate)
    try dependencies.persistence.save(recipe: recipe)
    let job = try dependencies.persistence.createPublishJob(recipeID: recipe.id)
    job.attemptID = attempt.id
    job.stage = .failed
    try dependencies.persistence.saveChanges()
    let publisher = PublishCoordinator(dependencies: dependencies, repository: RESTRepository(api: api), job: job)
    publisher.retry(job: job)
    try await waitForTimeline { job.isPreparing }
    let preview = Task { try await publisher.localPreview(for: recipe) }
    await Task.yield()
    release.finish()
    let built = try await preview.value
    #expect(job.stage == .validating)
    let chapterOnly = recipe.renderedDurationMilliseconds - FiveQLimits.endCardDurationMilliseconds
    #expect(built.timeline.durationMilliseconds == chapterOnly)
    let recovered = PublishCoordinator(dependencies: dependencies, job: job)
    let reopened = try await recovered.localPreview(for: recipe)
    #expect(reopened.timeline.durationMilliseconds == chapterOnly)
}

@MainActor
@Test("The timeline follows the latest scrub and never restores a preview after closing")
func editorPlaybackTimeline() async throws {
    let sample = try #require(Bundle(for: TimelineTestBundle.self).url(forResource: "FiveQSample", withExtension: "mp4"))
    let builder = DraftCompositionCache(
        builder: MediaCompositionBuilder(
            mediaResolver: RootedLocalMediaResolver(rootDirectory: sample.deletingLastPathComponent())
        ),
        persistence: try LocalPersistenceController(inMemory: true)
    )
    let recipe = EditRecipe(chapters: [EditChapter(
        questionID: UUID(),
        questionText: "Where is this?",
        asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"),
        clip: ClipEdit(
            source: LocalMediaReference(relativePath: sample.lastPathComponent), trimEndMilliseconds: 2_000,
            filter: .vivid, crop: .centeredSquare
        )
    )])
    let playback = EditorPlayback()
    defer { playback.stop() }
    playback.seek(to: 1_200)
    #expect(playback.time == 1_200)
    let preparation = Task { await playback.rebuild(recipe: recipe, builder: builder, at: 2_800) }
    try await waitForTimeline { playback.time == 2_800 }
    playback.seek(to: 3_200)
    await preparation.value
    let item = try #require(playback.player.currentItem)
    #expect(item.audioMix != nil)
    #expect(item.videoComposition != nil)
    #expect(playback.time == 3_200)
    playback.seek(to: 10_000)
    #expect(playback.time == 7_000)
    playback.seek(to: -1)
    #expect(playback.time == 0)
    playback.seek(to: 3_600)
    try await waitForTimeline {
        !playback.isPreparing && abs(playback.player.currentTime().seconds - 3.6) < 0.04
    }
    #expect(playback.time == 3_600)
    #expect(!playback.isPlaying)
    #expect(playback.message == nil)

    let pending = Task { await playback.rebuild(recipe: recipe, builder: builder, at: 1_000) }
    try await waitForTimeline { playback.time == 1_000 }
    #expect(playback.player.currentItem === item)
    playback.stop()
    await pending.value
    #expect(playback.time == 0)
    #expect(playback.player.currentItem == nil)
    #expect(!playback.isPreparing)
    #expect(!playback.isPlaying)
}

@MainActor
private func waitForTimeline(_ condition: () -> Bool) async throws {
    for _ in 0 ..< 500 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(condition(), "The editor preview did not reach the requested position")
}

@MainActor
@Test("Video loops across repeated endings without overriding a pause or unmuting")
func publishedVideoLoops() async throws {
    let sample = try #require(Bundle(for: TimelineTestBundle.self).url(forResource: "FiveQSample", withExtension: "mp4"))
    let player = AVPlayer(url: sample)
    player.isMuted = true
    let loop = VideoLoop(player: player)
    defer { player.pause(); withExtendedLifetime(loop) {} }
    let item = try #require(player.currentItem)
    let duration = try await item.asset.load(.duration)
    let nearEnd = duration - CMTime(value: 300, timescale: 1_000)
    for _ in 0..<2 {
        await player.seek(to: nearEnd, toleranceBefore: .zero, toleranceAfter: .zero)
        #expect(player.currentTime().seconds > 2)
        player.play()
        try await waitForTimeline {
            let time = player.currentTime().seconds
            return time > 0.05 && time < 2 && player.rate > 0
        }
        #expect(player.isMuted)
        #expect(player.currentItem === item)
    }
    player.pause()
    await player.seek(to: duration, toleranceBefore: .zero, toleranceAfter: .zero)
    NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
    try await Task.sleep(for: .milliseconds(100))
    #expect(player.rate == 0)
    #expect(player.currentTime().seconds > 2)
}
