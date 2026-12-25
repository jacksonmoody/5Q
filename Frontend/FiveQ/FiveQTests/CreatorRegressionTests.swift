@preconcurrency import AVFoundation
import FiveQData
import FiveQDomain
import Foundation
import Testing
@testable import FiveQ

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
        #expect(coordinator.progressFraction == 1)
        #expect(coordinator.isLocked)
        #expect(!coordinator.canRetry)
        #expect(coordinator.message == nil)
        #expect(job.lastErrorCode == nil)
        #expect(try persistence.publishJobs().map(\.id) == [job.id])
        let requests = await api.recordedRequests()
        #expect(requests == [statusRequest])
    }
}
