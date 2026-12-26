import FiveQData
import FiveQDomain
import FiveQMedia
import Foundation
import Testing
@testable import FiveQ

@MainActor
private struct RecoveryFixture {
    let dependencies: AppDependencies
    let lifecycle: PublishLifecycleController
    let api: MockAPIClient
    let job: PublishJobRecord

    init(_ state: PublishAttemptState) throws {
        let dependencies = try AppDependencies.mock()
        let recipe = EditRecipe()
        try dependencies.persistence.save(recipe: recipe)
        let job = try dependencies.persistence.createPublishJob(recipeID: recipe.id)
        let attempt = PublishAttempt(
            id: UUID(), state: state, chapters: [],
            endCardDurationMilliseconds: FiveQLimits.endCardDurationMilliseconds,
            leaseExpiresAt: .now.addingTimeInterval(300), createdAt: .now, updatedAt: .now
        )
        job.attemptID = attempt.id
        try dependencies.persistence.saveChanges()
        let api = MockAPIClient(fixtures: [
            try MockAPIFixture(for: APIRequest(
                method: .get, path: "/reel-publish-attempts/\(attempt.id.uuidString.lowercased())"
            ), response: attempt)
        ])
        self.dependencies = dependencies
        self.job = job
        self.api = api
        lifecycle = PublishLifecycleController(dependencies: dependencies, repository: RESTRepository(api: api))
    }
}

@MainActor
@Test("Only fresh validation polls quickly, and unchanged server replies cannot extend the window")
func validationPollingBacksOff() async throws {
    let fixture = try RecoveryFixture(.validating)
    let job = fixture.job
    let lifecycle = fixture.lifecycle
    #expect(await lifecycle.reconcileOnce() == .seconds(5))
    job.isPreparing = true
    job.stage = .uploading
    #expect(await lifecycle.reconcileOnce() == .seconds(5))
    #expect(await fixture.api.recordedRequests().isEmpty)

    job.isPreparing = false
    await lifecycle.handle(.succeeded(publishJobID: job.id, statusCode: 200))
    #expect(job.stage == .validating)
    let enteredValidation = job.updatedAt
    #expect(await lifecycle.reconcileOnce() == .seconds(1))
    #expect(job.updatedAt == enteredValidation)
    let earlier = Date.now.addingTimeInterval(-11)
    job.updatedAt = earlier
    #expect(await lifecycle.reconcileOnce() == .seconds(5))
    #expect(job.updatedAt == earlier)
    #expect(await fixture.api.recordedRequests().count == 3)
}

@MainActor
@Test("Finishing a staged upload wakes idle recovery and delivers one confirmation")
func stagedUploadWakesRecovery() async throws {
    let fixture = try RecoveryFixture(.succeeded)
    let publications = fixture.dependencies.persistence.publications
    let job = fixture.job
    job.isPreparing = true
    job.stage = .validating
    publications.start(job, publisher: PublishCoordinator(dependencies: fixture.dependencies))
    let monitor = Task { await fixture.lifecycle.monitorRecovery() }
    defer { monitor.cancel() }
    try await Task.sleep(for: .milliseconds(100))
    #expect(await fixture.api.recordedRequests().isEmpty)
    job.isPreparing = false
    publications.finishedPreparing(job)
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while job.stage == .validating && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(job.stage == .succeeded)
    #expect(publications.results.map(\.succeeded) == [true])
    #expect(await fixture.api.recordedRequests().count == 1)
    monitor.cancel()
    await monitor.value
}

@MainActor
@Test("An ambiguous upload keeps its retry grace period and eventually stops checking for delayed completion")
func unconfirmedTransferPollingIsBounded() async throws {
    let fixture = try RecoveryFixture(.waitingForUpload)
    let lifecycle = fixture.lifecycle
    let job = fixture.job
    job.stage = .uploading
    await lifecycle.handle(.failed(
        publishJobID: job.id, statusCode: nil, transportErrorCode: URLError.networkConnectionLost.rawValue
    ))
    #expect(await lifecycle.reconcileOnce() == .seconds(1))
    job.updatedAt = .now.addingTimeInterval(-15)
    #expect(await lifecycle.reconcileOnce() == .seconds(5))
    #expect(job.stage == .validating)
    job.updatedAt = .now.addingTimeInterval(-21)
    #expect(await lifecycle.reconcileOnce() == .seconds(5))
    #expect(job.stage == .failed)
    #expect(try fixture.dependencies.persistence.canRetry(job))
    #expect(await lifecycle.reconcileOnce() == .seconds(5))
    let requests = await fixture.api.recordedRequests()
    job.updatedAt = .now.addingTimeInterval(-121)
    #expect(await lifecycle.reconcileOnce() == .seconds(5))
    #expect(await fixture.api.recordedRequests() == requests)
}
