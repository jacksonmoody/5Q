@preconcurrency import AVFoundation
import FiveQData
import FiveQDomain
import FiveQMedia
import Foundation
import Testing
import UIKit
@testable import FiveQ

private final class PublishSampleBundle {}

@MainActor
@Test("Publishing renders an MP4 and retry requests the same upload with the source offline")
func publishRetryReusesRenderedMovie() async throws {
    let dependencies = try AppDependencies.mock()
    let root = dependencies.persistence.mediaRoot
    let sample = try #require(Bundle(for: PublishSampleBundle.self).url(forResource: "FiveQSample", withExtension: "mp4"))
    let imported = try await dependencies.videoImporter.importVideo(from: sample)
    let source = root.appending(path: imported.reference.relativePath)
    defer { try? FileManager.default.removeItem(at: source) }
    let chapter = EditChapter(
        questionID: UUID(), questionText: "Where do you go to unwind?",
        asker: ProfileSummary(id: UUID(), handle: "maya", displayName: "Maya"),
        clip: ClipEdit(source: imported.reference, trimEndMilliseconds: 1_000)
    )
    let recipe = EditRecipe(chapters: [chapter])
    let attempt = PublishAttempt(
        id: UUID(), state: .waitingForUpload,
        chapters: [PublishChapterManifest(position: 1, chapter: chapter)],
        endCardDurationMilliseconds: FiveQLimits.endCardDurationMilliseconds,
        leaseExpiresAt: .now.addingTimeInterval(300), createdAt: .now, updatedAt: .now
    )
    let path = "/reel-publish-attempts/\(attempt.id.uuidString.lowercased())"
    // Missing part signatures exercise automatic fallback to the full PUT.
    // Withhold the latter too, to test retry after losing access to the source.
    let api = try MockAPIClient(fixtures: [
        MockAPIFixture(for: APIRequest(method: .post, path: "/reel-publish-attempts"), response: attempt),
        MockAPIFixture(for: APIRequest(method: .get, path: path), response: attempt),
        MockAPIFixture(for: APIRequest(method: .post, path: path + "/renew"), response: attempt)
    ])
    let coordinator = PublishCoordinator(dependencies: dependencies, repository: RESTRepository(api: api))
    func waitForPreparation() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(90))
        while coordinator.isPreparing && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(!coordinator.isPreparing)
    }

    coordinator.publish(recipe: recipe)
    try await waitForPreparation()
    let job = try #require(coordinator.currentJob)
    let movie = try await dependencies.mediaFiles.renderedURL(jobID: job.id)
    defer { try? FileManager.default.removeItem(at: movie) }
    #expect(job.stage == .failed)
    #expect(coordinator.acceptedJobID == job.id)
    #expect(dependencies.persistence.publications.results.map(\.succeeded) == [false])
    #expect(coordinator.canRetry)
    #expect(job.attemptID == attempt.id)
    let inspection = try await MediaFileInspector().inspectMP4(at: movie)
    let duration = try await AVURLAsset(url: movie).load(.duration)
    #expect(abs(duration.seconds * 1_000 - Double(recipe.renderedDurationMilliseconds)) < 100)
    let create = APIRequestKey(method: .post, path: "/reel-publish-attempts")
    let upload = APIRequestKey(method: .post, path: path + "/upload")
    let part = APIRequestKey(method: .post, path: path + "/parts")
    let firstRequests = await api.recordedRequests()
    try #require(firstRequests.first == create && firstRequests.last == upload)
    let staged = firstRequests.dropFirst().dropLast()
    try #require(!staged.isEmpty && staged.allSatisfy { $0 == part })

    // A second render is now impossible. Reopening must use the stored MP4.
    try FileManager.default.removeItem(at: source)
    coordinator.displayJob(for: recipe.id)
    coordinator.retry(job: job)
    try await waitForPreparation()
    let requests = await api.recordedRequestDetails()
    // Only the retry renews the original reservation before checking the saved file.
    let check = APIRequestKey(method: .get, path: path)
    let renew = APIRequestKey(method: .post, path: path + "/renew")
    #expect(requests.map(\.key) == firstRequests + [check, renew, upload])
    let uploads = requests.filter { $0.key == upload }
    try #require(uploads.count == 2)
    for request in uploads {
        let body = try #require(request.body)
        let payload = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        #expect(payload?["byteLength"] as? Int64 == inspection.byteCount)
        #expect(payload?["checksumSha256"] as? String == inspection.sha256)
    }
    #expect(try dependencies.persistence.publishJobs().map(\.id) == [job.id])
    #expect(dependencies.persistence.publications.results.map(\.jobID) == [job.id])
}

@MainActor
@Test("Completion and expiration release only their own publish preparation once")
func retryIgnoresDelayedPublishExpiration() {
    var expirations: [@MainActor @Sendable () -> Void] = []
    var ended: [Int] = []
    func start() -> PublishPreparation {
        PublishPreparation(begin: { expire in
            expirations.append(expire)
            return UIBackgroundTaskIdentifier(rawValue: expirations.count)
        }, end: { ended.append($0.rawValue) })
    }

    let first = start()
    first.endBackgroundTime()
    let retry = start()
    expirations[0]()
    #expect(ended == [1])
    expirations[1]()
    #expect(ended == [1, 2])
    retry.endBackgroundTime()
    #expect(ended == [1, 2])
}

@MainActor
@Test("A denied background request has no grant to release")
func publishWithoutBackgroundTime() {
    let preparation = PublishPreparation(begin: { _ in .invalid }, end: { _ in
        Issue.record("Ended an invalid background task")
    })
    preparation.endBackgroundTime()
}

@MainActor
@Test("Opening a full-screen preview keeps the editor's mute selection")
func creatorPreviewRetainsMute() {
    let playback = EditorPlayback()
    playback.toggleMute()
    #expect(playback.player.isMuted)
    // Presenting the cover tears down the inline player before the new item is ready.
    playback.stop()
    let muted = playback.fullScreenPlayer(for: AVPlayerItem(asset: AVMutableComposition()))
    #expect(muted.isMuted)
    muted.isMuted = false
    playback.syncPreviewMute(from: muted, active: false)
    #expect(!playback.isMuted)
    #expect(!playback.player.isMuted)
    let audible = playback.fullScreenPlayer(for: AVPlayerItem(asset: AVMutableComposition()))
    #expect(!audible.isMuted)
    audible.isMuted = true
    playback.syncPreviewMute(from: audible, active: false)
    #expect(playback.isMuted)
    #expect(playback.player.isMuted)
}

@MainActor
@Test("Retry reconciles a finished or validating upload from one authoritative response")
func retryUsesConfirmedPublishState() async throws {
    for state in [PublishAttemptState.succeeded, .validating] {
        let fixture = try PublishRecoveryFixture(local: .failed, remote: state)
        fixture.coordinator.retry(job: fixture.job)
        // A second tap can arrive before the first network request starts.
        #expect(fixture.coordinator.isLocked)
        #expect(!fixture.coordinator.canRetry)
        fixture.coordinator.retry(job: fixture.job)
        fixture.coordinator.publish(recipe: fixture.recipe)
        try await fixture.verifyReconciliation(expected: state == .succeeded ? .succeeded : .validating)
    }
}

@MainActor
@Test("A canceled local upload that reached the server is never published twice")
func canceledPublishChecksRemoteOutcome() async throws {
    let fixture = try PublishRecoveryFixture(local: .canceled, remote: .succeeded)
    fixture.coordinator.publish(recipe: fixture.recipe)
    try await fixture.verifyReconciliation(expected: .succeeded)
}

@MainActor
@Test("Replacing a legacy attempt drops its cached movie before rendering the 5Q ending")
func replacementDiscardsLegacyRender() async throws {
    let replacementID = UUID()
    let fixture = try PublishRecoveryFixture(local: .failed, remote: .canceled, replacementID: replacementID)
    let job = fixture.job
    job.renderedRelativePath = "renders/legacy.mp4"
    job.byteLength = 15_000
    job.checksumSHA256 = "legacy"
    try fixture.persistence.saveChanges()
    fixture.coordinator.retry(job: job)
    try await fixture.waitForPreparation()

    // The source movie is deliberately absent. A later retry must start from
    // the new attempt without picking up the old file even if this render fails.
    #expect(job.attemptID == replacementID)
    #expect(job.stage == .failed)
    #expect(job.renderedRelativePath == nil)
    #expect(job.byteLength == nil)
    #expect(job.checksumSHA256 == nil)
    let requests = await fixture.api.recordedRequestDetails()
    let body = try #require(requests.last?.body)
    let manifest = try JSONSerialization.jsonObject(with: body) as? [String: Any]
    #expect(manifest?["endCardDurationMs"] as? Int == FiveQLimits.endCardDurationMilliseconds)
}

@MainActor
private struct PublishRecoveryFixture {
    let recipe: EditRecipe
    let job: PublishJobRecord
    let coordinator: PublishCoordinator
    let persistence: LocalPersistenceController
    let api: MockAPIClient
    let statusRequest: APIRequestKey

    init(local: PublishJobStage, remote: PublishAttemptState, replacementID: UUID? = nil) throws {
        let dependencies = try AppDependencies.mock()
        persistence = dependencies.persistence
        let chapter = EditChapter(
            questionID: UUID(), questionText: "What are you reading?",
            asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"),
            clip: ClipEdit(source: LocalMediaReference(relativePath: "imports/answer.mov"), trimEndMilliseconds: 2_000)
        )
        recipe = EditRecipe(chapters: [chapter])
        try persistence.save(recipe: recipe)
        job = try persistence.createPublishJob(recipeID: recipe.id)
        let attemptID = UUID()
        job.attemptID = attemptID
        job.stage = local
        job.lastErrorCode = "interrupted"
        try persistence.saveChanges()
        let request = APIRequest<PublishAttempt>(
            method: .get, path: "/reel-publish-attempts/\(attemptID.uuidString.lowercased())"
        )
        let attempt = PublishAttempt(
            id: attemptID, state: remote,
            chapters: [PublishChapterManifest(position: 1, chapter: chapter)],
            leaseExpiresAt: .now.addingTimeInterval(60), createdAt: .now, updatedAt: .now
        )
        var fixtures = try [MockAPIFixture(for: request, response: attempt)]
        if let replacementID {
            let create = APIRequest<PublishAttempt>(method: .post, path: "/reel-publish-attempts")
            let replacement = PublishAttempt(
                id: replacementID, state: .waitingForUpload, chapters: attempt.chapters,
                endCardDurationMilliseconds: FiveQLimits.endCardDurationMilliseconds,
                leaseExpiresAt: .now.addingTimeInterval(60), createdAt: .now, updatedAt: .now
            )
            fixtures.append(try MockAPIFixture(for: create, response: replacement))
        }
        api = MockAPIClient(fixtures: fixtures)
        statusRequest = request.key
        coordinator = PublishCoordinator(dependencies: dependencies, repository: RESTRepository(api: api))
        coordinator.displayJob(for: recipe.id)
    }

    func waitForPreparation() async throws {
        for _ in 0 ..< 500 {
            if !coordinator.isPreparing { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!coordinator.isPreparing)
    }

    func verifyReconciliation(expected: PublishJobStage) async throws {
        try await waitForPreparation()
        #expect(coordinator.stage == expected)
        #expect(coordinator.progressFraction == (expected == .succeeded ? 1 : 0.95))
        #expect(coordinator.isLocked)
        #expect(!coordinator.canRetry)
        #expect(coordinator.message == nil)
        #expect(job.lastErrorCode == nil)
        #expect(try persistence.publishJobs().map(\.id) == [job.id])
        let requests = await api.recordedRequests()
        #expect(requests == [statusRequest])
    }
}

@MainActor
@Test("A publishing draft leaves Answer immediately, survives a stale refresh and returns if validation fails")
func publishingHidesQuestionsUntilOutcome() async throws {
    let dependencies = try AppDependencies.mock()
    let inbox = CreatorModel(draftID: nil, dependencies: dependencies)
    await inbox.load()
    let question = try #require(inbox.availableQuestions.first)
    inbox.toggle(question)
    try #require(inbox.createChapters())
    let recipe = inbox.recipe
    let store = dependencies.persistence
    let job = try store.createPublishJob(recipeID: recipe.id)
    let publisher = inbox.publisher
    job.isPreparing = true
    store.publications.start(job, publisher: publisher)
    inbox.refreshPublications()
    #expect(inbox.activePublications.first === publisher)
    #expect(inbox.availableQuestions.isEmpty)
    #expect(inbox.selectedQuestionIDs.isEmpty)
    #expect(inbox.savedDrafts.isEmpty)

    job.stage = .uploading
    job.isPreparing = false
    store.publications.finishedPreparing(job)
    let another = CreatorModel(draftID: nil, dependencies: dependencies)
    await another.load()
    #expect(another.availableQuestions.isEmpty)
    #expect(another.savedDrafts.isEmpty)
    #expect(another.activePublications.first?.currentJob?.id == job.id)
    #expect(store.publications.results.isEmpty)

    job.stage = .failed
    store.publications.changed(job)
    another.refreshPublications()
    #expect(another.activePublications.isEmpty)
    #expect(another.availableQuestions.map(\.id) == [question.id])
    #expect(another.savedDrafts.map(\.id) == [recipe.id])
    let failed = try #require(store.publications.results.first)
    #expect(!failed.succeeded)

    job.isPreparing = true
    store.publications.start(job, publisher: publisher)
    #expect(store.publications.results.isEmpty)
    job.stage = .succeeded
    job.isPreparing = false
    store.publications.finishedPreparing(job)
    store.publications.dismiss(failed)
    await another.load()
    #expect(another.availableQuestions.isEmpty)
    #expect(another.savedDrafts.isEmpty)
    #expect(another.activePublications.isEmpty)
    #expect(store.publications.results.map(\.succeeded) == [true])
    #expect(store.scoped(to: UUID()).publications.results.isEmpty)
}

@MainActor
@Test("Upload progress is throttled per job without delaying completion, failure or retry")
func uploadProgressThrottlesPerJob() async throws {
    let dependencies = try AppDependencies.mock()
    let store = dependencies.persistence
    let lifecycle = PublishLifecycleController(dependencies: dependencies)
    let start = ContinuousClock().now
    func makeJob() async throws -> PublishJobRecord {
        let recipe = EditRecipe()
        try store.save(recipe: recipe)
        let job = try store.createPublishJob(recipeID: recipe.id)
        let attempt = try await dependencies.repository.createAttempt(chapters: [], idempotencyKey: job.id)
        job.attemptID = attempt.id
        job.stage = .uploading
        try store.saveChanges()
        return job
    }
    func progress(_ job: PublishJobRecord, _ sent: Int64, at milliseconds: Int) async {
        await lifecycle.handle(
            .progress(publishJobID: job.id, bytesSent: sent, bytesExpected: 100),
            now: start.advanced(by: .milliseconds(milliseconds))
        )
    }

    let first = try await makeJob()
    let second = try await makeJob()
    await progress(first, 10, at: 0)
    let saved = first.updatedAt
    await progress(first, 25, at: 100)
    await progress(second, 35, at: 100)
    #expect(first.progressFraction == 0.1)
    #expect(first.updatedAt == saved)
    #expect(second.progressFraction == 0.35)
    await progress(first, 50, at: 250)
    await progress(first, 30, at: 510)
    #expect(first.progressFraction == 0.5)
    await progress(first, 75, at: 520)
    #expect(first.progressFraction == 0.75)
    await progress(first, 100, at: 530)
    #expect(first.progressFraction == 1)
    await lifecycle.handle(.succeeded(publishJobID: first.id, statusCode: 200))
    #expect(first.stage == .validating)
    await progress(first, 20, at: 900)
    #expect(first.stage == .validating)
    #expect(first.progressFraction == 1)

    await lifecycle.handle(.failed(publishJobID: second.id, statusCode: 503, transportErrorCode: nil))
    #expect(second.stage == .failed)
    #expect(second.lastErrorCode == "http_503")
    second.stage = .uploading
    await lifecycle.handle(.queued(publishJobID: second.id, taskIdentifier: 2))
    #expect(second.progressFraction == 0)
    await progress(second, 5, at: 120)
    #expect(second.progressFraction == 0.05)
}

@MainActor
@Test("Canceled transfers stay quiet and an unconfirmed upload becomes retryable after the grace period")
func lostUploadResponseCanRecover() async throws {
    let dependencies = try AppDependencies.mock()
    let store = dependencies.persistence
    let recipe = EditRecipe()
    try store.save(recipe: recipe)
    let job = try store.createPublishJob(recipeID: recipe.id)
    let attempt = try await dependencies.repository.createAttempt(chapters: [], idempotencyKey: job.id)
    job.attemptID = attempt.id
    job.stage = .uploading
    try store.saveChanges()
    let lifecycle = PublishLifecycleController(dependencies: dependencies)
    await lifecycle.handle(.failed(
        publishJobID: job.id, statusCode: nil, transportErrorCode: URLError.cancelled.rawValue
    ))
    #expect(store.publications.results.isEmpty)
    #expect(job.stage == .uploading)
    await lifecycle.handle(.failed(
        publishJobID: job.id, statusCode: nil, transportErrorCode: URLError.networkConnectionLost.rawValue
    ))
    #expect(job.stage == .validating)
    #expect(store.publications.results.isEmpty)
    job.updatedAt = .now.addingTimeInterval(-21)
    await lifecycle.reconcileServerState(for: job)
    #expect(job.stage == .failed)
    #expect(try store.canRetry(job))
    #expect(store.publications.results.map(\.succeeded) == [false])
    await lifecycle.handle(.succeeded(publishJobID: job.id, statusCode: 200))
    #expect(job.stage == .failed)
    try store.deleteRecipe(id: recipe.id)
    #expect(store.publications.results.isEmpty)
}
