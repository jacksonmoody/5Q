import Foundation
import Observation

/// Scoped to the signed-in persistence store. SwiftData remains the source of
/// truth, including uploads that outlive the view or a previous app launch.
@MainActor
@Observable
final class PublicationUpdates {
    struct Result: Identifiable {
        let id = UUID()
        let jobID: UUID
        let recipeID: UUID
        let succeeded: Bool
    }

    let covers = PublicationCovers()
    // Keep the local tile until the profile response actually includes the post.
    // Only this session's new successes are eligible, never historical jobs.
    @ObservationIgnored private(set) var awaitingProfile: Set<UUID> = []

    func receivedProfileVideo(for jobID: UUID) {
        awaitingProfile.remove(jobID)
    }

    private(set) var revision = 0
    private(set) var lastSuccess: UUID?
    private(set) var inboxRefresh = 0
    private(set) var results: [Result] = []
    @ObservationIgnored private var preparing: [UUID: PublishCoordinator] = [:]

    func publisher(for job: PublishJobRecord) -> PublishCoordinator? { preparing[job.id] }

    func start(_ job: PublishJobRecord, publisher: PublishCoordinator) {
        preparing[job.id] = publisher
        results.removeAll { $0.recipeID == job.recipeID }
        revision += 1
    }

    func finishedPreparing(_ job: PublishJobRecord) {
        preparing[job.id] = nil
        changed(job)
    }

    func changed(_ job: PublishJobRecord) {
        // The coordinator notifies once isPreparing clears, even when a
        // URLSession callback arrives synchronously during the handoff.
        guard !job.isPreparing else { return }
        revision += 1
        if job.stage == .failed || job.stage == .canceled { reservationReleased() }
        dismissResults(for: job.recipeID)
        guard job.stage == .succeeded || job.stage == .failed else { return }
        if job.stage == .succeeded {
            if job.publishedReelID != nil { awaitingProfile.insert(job.id) }
            lastSuccess = job.id
        }
        results.append(Result(jobID: job.id, recipeID: job.recipeID, succeeded: job.stage == .succeeded))
    }

    func reservationReleased() {
        inboxRefresh += 1
    }

    func endSession() {
        for publisher in preparing.values { publisher.stopPreparingForSignOut() }
        preparing.removeAll()
        covers.removeAll()
        awaitingProfile.removeAll()
        results.removeAll()
    }

    func dismissResults(for recipeID: UUID) {
        results.removeAll { $0.recipeID == recipeID }
    }

    func dismiss(_ result: Result) {
        results.removeAll { $0.id == result.id }
    }
}
