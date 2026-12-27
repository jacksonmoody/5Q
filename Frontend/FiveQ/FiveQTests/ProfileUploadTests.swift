@preconcurrency import AVFoundation
import FiveQDomain
import Foundation
import Testing
@testable import FiveQ

private final class UploadTestBundle {}

@MainActor
@Test("Only the author can preview a pending edit and its chosen cover before an MP4 exists")
func privateVideoDuringRender() async throws {
    let dependencies = try AppDependencies.mock()
    let store = dependencies.persistence
    let owner = try #require(store.ownerProfileID)
    let sample = try #require(Bundle(for: UploadTestBundle.self).url(forResource: "FiveQSample", withExtension: "mp4"))
    let media = try await dependencies.videoImporter.importVideo(from: sample)
    let file = store.mediaRoot.appending(path: media.reference.relativePath)
    defer { try? FileManager.default.removeItem(at: file) }
    var chapter = EditChapter(
        questionID: UUID(), questionText: "Where was this?",
        asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"),
        clip: ClipEdit(source: media.reference, trimEndMilliseconds: 2_000)
    )
    chapter.coverFrameMilliseconds = 500
    chapter.clip?.filter = .vivid
    let recipe = EditRecipe(chapters: [chapter])
    try store.save(recipe: recipe)
    let job = try store.createPublishJob(recipeID: recipe.id)
    job.isPreparing = true
    job.stage = .exporting
    let publisher = PublishCoordinator(dependencies: dependencies, job: job)
    store.publications.start(job, publisher: publisher)
    var uploads = ProfileUploads()
    uploads.refresh(owner: UUID(), dependencies: dependencies, reels: [])
    #expect(uploads.pending.isEmpty)
    uploads.refresh(owner: owner, dependencies: dependencies, reels: [])
    let pending = try #require(uploads.pending.first)
    #expect(pending.publisher === publisher)
    let item = try await pending.makeItem()
    #expect(item.videoComposition != nil)
    #expect(job.renderedRelativePath == nil)
    let cover = await store.publications.covers.image(for: job, in: store)
    let repeated = await store.publications.covers.image(for: job, in: store)
    #expect(cover != nil && cover === repeated)
    let other = store.scoped(to: UUID())
    let foreign = await store.publications.covers.image(for: job, in: other)
    #expect(foreign == nil)
    store.endSession()
    uploads.refresh(owner: owner, dependencies: dependencies, reels: [])
    #expect(uploads.pending.isEmpty)
    await #expect(throws: CancellationError.self) { try await pending.makeItem() }
}

@MainActor
@Test("Local tiles disappear on failure or cancellation and yield to a single confirmed video")
func privateVideoHandoff() throws {
    let dependencies = try AppDependencies.mock()
    let store = dependencies.persistence
    let owner = try #require(store.ownerProfileID)
    let asker = ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex")
    let chapter = EditChapter(questionID: UUID(), questionText: "Where was this?", asker: asker)
    let recipe = EditRecipe(chapters: [chapter])
    try store.save(recipe: recipe)
    let job = try store.createPublishJob(recipeID: recipe.id)
    let publisher = PublishCoordinator(dependencies: dependencies, job: job)
    var uploads = ProfileUploads()
    func video(by author: UUID, question: UUID) -> Reel {
        let part = ReelChapter(
            id: UUID(), position: 1, questionID: question, questionText: chapter.questionText, asker: asker,
            timelineStartMilliseconds: 0, titleDurationMilliseconds: 1_000, answerDurationMilliseconds: 1_275,
            transitionDurationMilliseconds: 300, totalDurationMilliseconds: 2_575,
            theme: .light, transition: .crossfade, transitionAccentColor: .fiveQBlue
        )
        return Reel(
            id: UUID(), author: ProfileSummary(id: author, handle: "pat", displayName: "Pat"), chapters: [part],
            media: ReelMedia(url: URL(filePath: "/test.mp4"), durationMilliseconds: 2_575, coverFrameMilliseconds: 0),
            likeCount: 0, commentCount: 0, uniqueViewCount: 0, shareCount: 0, viewerHasLiked: false, publishedAt: .now
        )
    }
    let live = video(by: owner, question: chapter.questionID)
    let other = video(by: UUID(), question: chapter.questionID)
    let sameText = video(by: owner, question: UUID())
    for stage in [PublishJobStage.failed, .canceled, .succeeded] {
        job.stage = .draft
        job.isPreparing = true
        store.publications.start(job, publisher: publisher)
        uploads.refresh(owner: owner, dependencies: dependencies, reels: [])
        #expect(uploads.visible(excluding: [other, sameText]).count == 1)
        #expect(uploads.visible(excluding: [live]).isEmpty)
        job.isPreparing = false
        job.stage = stage
        if stage == .succeeded { job.publishedReelID = live.id }
        store.publications.finishedPreparing(job)
        uploads.refresh(owner: owner, dependencies: dependencies, reels: [])
        #expect(uploads.pending.count == (stage == .succeeded ? 1 : 0))
    }
    let differentID = video(by: owner, question: chapter.questionID)
    #expect(uploads.visible(excluding: [differentID]).count == 1)
    uploads.refresh(owner: owner, dependencies: dependencies, reels: [live])
    #expect(uploads.pending.isEmpty)
    #expect(uploads.published[live.id]?.id == job.id)
    #expect(store.publications.awaitingProfile.isEmpty)
    uploads.refresh(owner: owner, dependencies: dependencies, reels: [])
    #expect(uploads.pending.isEmpty)
    // An earlier request can return a late success after another edit.
    // Never use the newer draft to represent the older public post.
    try store.save(recipe: recipe)
    #expect(try store.recipe(forPublication: job) == nil)
    store.publications.changed(job)
    uploads.refresh(owner: owner, dependencies: dependencies, reels: [])
    #expect(uploads.pending.isEmpty)
}
