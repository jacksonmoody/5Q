import FiveQData
import FiveQDomain
import FiveQMedia
import Foundation
import Observation
import UIKit

@MainActor
@Observable
final class PublishCoordinator {
    private(set) var acceptedJobID: UUID?
    private(set) var activeJobID: UUID?
    // Cancellation must target only this publication, even if another editor opens.
    private let exporter = MediaExporter()
    let compositions: DraftCompositionCache
    @ObservationIgnored private var waitingPreviews: [CheckedContinuation<Void, Never>] = []
    // The background uploader updates the same SwiftData record after export
    // returns. Reading it here keeps the editor in sync with the final outcome.
    private(set) var currentJob: PublishJobRecord?
    var persistence: LocalPersistenceController { dependencies.persistence }
    private var exportProgress = 0.0
    var stage: PublishJobStage? { currentJob?.stage }
    var progressFraction: Double {
        guard let job = currentJob else { return 0 }
        // Stored transfer progress remains a byte ratio for background recovery.
        // Share a single scale across rendering, transfer and server validation.
        switch job.stage {
        case .draft: return 0.04
        case .exporting: return 0.08 + 0.52 * min(1, max(0, exportProgress))
        case .readyToUpload, .uploading:
            let staged = Double(job.stagedBytes) / Double(max(1, job.byteLength ?? 1))
            let transferred = job.stage == .uploading ? job.progressFraction : 0
            return 0.60 + 0.34 * min(1, max(staged, transferred))
        case .validating: return 0.95
        case .succeeded: return 1
        case .failed, .canceled: return 0
        }
    }
    var isPreparing: Bool { activeTask != nil }
    var isLocked: Bool { isPreparing || currentJob?.isInProgress == true || stage == .succeeded }
    var canRetry: Bool {
        guard !isLocked, let currentJob else { return false }
        return (try? dependencies.persistence.canRetry(currentJob)) == true
    }
    private(set) var message: String?
    var durationAlert: String?

    private let dependencies: AppDependencies
    private let repository: any PublishRepository
    private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var partTask: Task<[RenderPart], Error>?
    @ObservationIgnored private var activePreparation: PublishPreparation?

    init(dependencies: AppDependencies, repository: (any PublishRepository)? = nil, job: PublishJobRecord? = nil) {
        currentJob = job
        self.dependencies = dependencies
        self.repository = repository ?? dependencies.repository
        compositions = DraftCompositionCache(
            builder: dependencies.compositionBuilder, persistence: dependencies.persistence
        )
    }

    func localPreview(for recipe: EditRecipe) async throws -> BuiltMediaComposition {
        guard let job = currentJob, job.recipeID == recipe.id
        else { throw LocalPersistenceController.AccessError.unavailableDraft }
        try await waitForPreview(of: job)
        return try await compositions.build(recipe: recipe, includeEndCard: job.includesEndCard ?? true)
    }

    func waitForPreview(of job: PublishJobRecord) async throws {
        guard currentJob === job, let ownerID = persistence.ownerProfileID, job.ownerProfileID == ownerID
        else { throw CancellationError() }
        // Only retries can have a legacy manifest with no ending. Wait for
        // that decision before opening a file that might be replaced.
        if activeJobID == job.id, job.stage == .draft, job.attemptID != nil {
            await withCheckedContinuation { waitingPreviews.append($0) }
        }
        try Task.checkCancellation()
        guard currentJob === job, job.stage != .failed, job.stage != .canceled,
              ownerID == persistence.ownerProfileID else { throw CancellationError() }
    }

    private func resumeWaitingPreviews() {
        for request in waitingPreviews { request.resume() }
        waitingPreviews.removeAll()
    }

    func displayJob(for recipeID: UUID) {
        guard activeTask == nil else { return }
        let jobs = (try? dependencies.persistence.publishJobs().filter { $0.recipeID == recipeID }) ?? []
        currentJob = jobs.first(where: \.isInProgress) ?? jobs.first
        if currentJob != nil { dependencies.persistence.publications.dismissResults(for: recipeID) }
        message = nil
        durationAlert = nil
    }

    func checkDuration(of recipe: EditRecipe) -> Bool {
        guard recipe.exceedsPublishDurationLimit else {
            durationAlert = nil
            return true
        }
        // Round up so trimming the displayed amount always leaves enough room.
        let excess = recipe.renderedDurationMilliseconds - FiveQLimits.maximumReelDurationMilliseconds
        let trim = Duration.seconds((excess + 999) / 1_000)
            .formatted(.units(allowed: [.minutes, .seconds], width: .wide))
        durationAlert = "Trim at least \(trim) to publish"
        return false
    }

    func publish(recipe: EditRecipe) {
        guard !isLocked, checkDuration(of: recipe) else { return }
        message = nil
        activeTask = Task {
            defer { activeTask = nil }
            do {
                _ = try MediaTimelineBuilder.build(for: recipe)
                // Local cancellation can finish before the server releases its lease.
                if let prior = currentJob, prior.recipeID == recipe.id, let id = prior.attemptID {
                    guard try await releasePriorAttempt(id, job: prior) else { return }
                }
                try dependencies.persistence.save(recipe: recipe)
                let job = try dependencies.persistence.createPublishJob(recipeID: recipe.id)
                await performPublish(job: job, recipe: recipe, existingAttemptID: nil)
            } catch {
                message = (error as? LocalizedError)?.errorDescription
                    ?? "The video could not be prepared."
            }
        }
    }

    // An interrupted upload may still reserve the questions on the server.
    // A fresh publish must release that reservation, or resume displaying
    // the existing publication if the upload already made it through.
    private func releasePriorAttempt(_ id: UUID, job: PublishJobRecord) async throws -> Bool {
        let prior = try await repository.attempt(id: id)
        guard dependencies.persistence.ownerProfileID != nil else { return false }
        switch prior.state {
        case .succeeded:
            job.includesEndCard = prior.endCardDurationMilliseconds != nil
            acceptedJobID = job.id
            update(job: job, stage: .succeeded, fraction: 1, reelID: prior.reelID)
            return false
        case .validating:
            job.includesEndCard = prior.endCardDurationMilliseconds != nil
            acceptedJobID = job.id
            update(job: job, stage: .validating, fraction: 1)
            return false
        case .waitingForUpload:
            let result = try await repository.cancelAttempt(id: id)
            if result.state == .succeeded {
                acceptedJobID = job.id
                update(job: job, stage: .succeeded, fraction: 1, reelID: result.reelID)
                return false
            }
            guard result.state == .canceled else {
                message = "The previous upload is still finishing. Please try again."
                return false
            }
        case .expired, .failed, .canceled:
            break
        }
        update(job: job, stage: .canceled, fraction: job.progressFraction)
        return true
    }

    func retry(job: PublishJobRecord) {
        guard currentJob === job, canRetry else { return }
        activeTask = Task {
            defer { activeTask = nil }
            guard (try? dependencies.persistence.canRetry(job)) == true,
                  let recipe = try? dependencies.persistence.recipe(id: job.recipeID) else {
                message = "This draft changed. Publish it again to use the latest edit."
                return
            }
            guard checkDuration(of: recipe) else { return }
            await performPublish(job: job, recipe: recipe, existingAttemptID: job.attemptID)
        }
    }

    func stopPreparingForSignOut() {
        compositions.cancel()
        resumeWaitingPreviews()
        guard stage?.isTransferring != true || partTask != nil else { return }
        activeTask?.cancel()
        partTask?.cancel()
        Task { await exporter.cancel() }
        activePreparation?.endBackgroundTime()
    }

    func cancel() {
        guard let jobID = activeJobID else { return }
        activeTask?.cancel()
        compositions.cancel()
        resumeWaitingPreviews()
        partTask?.cancel()
        Task { await exporter.cancel() }
        Task { await dependencies.uploads.cancel(publishJobID: jobID) }
        activePreparation?.endBackgroundTime()
        currentJob?.stage = .canceled
        try? dependencies.persistence.saveChanges()
    }

    func cancel(job: PublishJobRecord) {
        guard job.stage == .uploading || job.stage == .validating else { return }
        Task {
            await dependencies.uploads.cancel(publishJobID: job.id)
            guard job.stage.isTransferring, dependencies.persistence.ownerProfileID != nil else { return }
            if let attemptID = job.attemptID {
                do {
                    let attempt = try await repository.cancelAttempt(id: attemptID)
                    if attempt.state == .succeeded {
                        update(job: job, stage: .succeeded, fraction: 1, reelID: attempt.reelID)
                    } else {
                        update(job: job, stage: .canceled, fraction: job.progressFraction)
                    }
                } catch {
                    let attempt = try? await repository.attempt(id: attemptID)
                    switch attempt?.state {
                    case .succeeded:
                        update(job: job, stage: .succeeded, fraction: 1, reelID: attempt?.reelID)
                    case .canceled:
                        update(job: job, stage: .canceled, fraction: job.progressFraction)
                    default:
                        message = "Cancellation could not be confirmed. The job remains recoverable."
                    }
                }
            } else {
                update(job: job, stage: .canceled, fraction: job.progressFraction)
            }
        }
    }

    private func performPublish(
        job: PublishJobRecord,
        recipe: EditRecipe,
        existingAttemptID: UUID?
    ) async {
        currentJob = job
        activeJobID = job.id
        job.isPreparing = true
        if job.stage.supportsRetry { update(job: job, stage: .draft, fraction: 0) }
        dependencies.persistence.publications.start(job, publisher: self)
        acceptedJobID = job.id
        let preparation = PublishPreparation()
        activePreparation = preparation
        defer {
            preparation.endBackgroundTime()
            activePreparation = nil
            resumeWaitingPreviews()
            compositions.finishPublishing()
            if job.stage == .canceled || job.stage == .failed { compositions.cancel() }
            job.isPreparing = false
            activeJobID = nil
            if dependencies.persistence.ownerProfileID != nil {
                dependencies.persistence.publications.finishedPreparing(job)
            }
        }
        var exportLeaseRenewalTask: Task<Void, Never>?
        defer { exportLeaseRenewalTask?.cancel() }
        message = nil
        do {
            let manifests = recipe.chapters.enumerated().map {
                PublishChapterManifest(position: $0.offset + 1, chapter: $0.element)
            }
            let attempt: PublishAttempt
            if let existingAttemptID {
                let existing = try await repository.attempt(id: existingAttemptID)
                if existing.state != .succeeded { try Task.checkCancellation() }
                switch existing.state {
                case .failed, .expired:
                    attempt = try await repository.retryAttempt(id: existingAttemptID)
                case .waitingForUpload where existing.leaseExpiresAt > .now:
                    attempt = try await repository.renewAttempt(id: existingAttemptID)
                case .canceled, .waitingForUpload:
                    // A server may still report a lapsed lease as waiting.
                    attempt = try await repository.createAttempt(
                        chapters: manifests,
                        idempotencyKey: UUID()
                    )
                    // A legacy render lacks the ending required by a new attempt.
                    // Invalidate it in the same save that installs the replacement.
                    if existing.endCardDurationMilliseconds != attempt.endCardDurationMilliseconds {
                        job.renderedRelativePath = nil
                        job.byteLength = nil
                        job.checksumSHA256 = nil
                    }
                    job.attemptID = attempt.id
                    try dependencies.persistence.saveChanges()
                case .validating, .succeeded:
                    attempt = existing
                }
            } else {
                // Prepare only the composition while authorization is in flight.
                // A retry can already have an exact MP4 and must not need its sources.
                if job.renderedRelativePath == nil {
                    try compositions.prepare(recipe: recipe, forPublish: true)
                }
                attempt = try await repository.createAttempt(
                    chapters: manifests,
                    idempotencyKey: job.id
                )
                job.attemptID = attempt.id
                try dependencies.persistence.saveChanges()
            }

            job.includesEndCard = attempt.endCardDurationMilliseconds != nil
            resumeWaitingPreviews()
            if attempt.state == .validating || attempt.state == .succeeded {
                update(job: job, stage: attempt.state == .succeeded ? .succeeded : .validating,
                       fraction: 1, reelID: attempt.reelID)
                return
            }
            try Task.checkCancellation()
            job.stagedBytes = 0
            update(job: job, stage: .exporting, fraction: 0)
            exportLeaseRenewalTask = Task { [publishing = repository] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(5 * 60))
                        guard !Task.isCancelled else { return }
                        _ = try await publishing.renewAttempt(id: attempt.id)
                    } catch is CancellationError {
                        return
                    } catch {
                        // The next heartbeat or upload request can still
                        // extend an active lease after a transient failure.
                    }
                }
            }
            let prepared = try await prepareExactRender(
                job: job,
                recipe: recipe,
                attempt: attempt,
                preparation: preparation
            )
            try Task.checkCancellation()
            if let parts = prepared.parts, let remote = repository as? any RenderPartRepository {
                try await commitParts(parts, remote: remote, job: job, attemptID: attempt.id,
                                      byteLength: prepared.byteLength, checksum: prepared.checksum)
                return
            }
            exportLeaseRenewalTask?.cancel()
            exportLeaseRenewalTask = nil

            try Task.checkCancellation()
            // Creating the upload checks the lease and extends the attempt
            // and all its question reservations in one transaction.
            let upload = try await repository.createUpload(
                attemptID: attempt.id,
                byteLength: prepared.byteLength,
                checksumSHA256: prepared.checksum
            )
            guard upload.upload.expiresAt > .now else {
                throw PublishCoordinatorError.expiredUploadInstruction
            }
            try Task.checkCancellation()
            guard dependencies.persistence.ownerProfileID != nil else { throw CancellationError() }
            #if DEBUG && targetEnvironment(simulator)
            if dependencies.isMock, let mock = dependencies.repository as? InMemoryFiveQRepository,
               ProcessInfo.processInfo.arguments.contains("-fiveq-test-publish") {
                await mock.completeTestUpload(attemptID: attempt.id)
                update(job: job, stage: .validating, fraction: 1)
                return
            }
            #endif
            update(job: job, stage: .uploading, fraction: 0)
            _ = try await dependencies.uploads.enqueue(
                fileURL: prepared.url,
                instruction: upload.upload,
                publishJobID: job.id
            )
            try Task.checkCancellation()
        } catch {
            guard dependencies.persistence.ownerProfileID != nil else { return }
            if Task.isCancelled || error is CancellationError {
                update(job: job, stage: .canceled, fraction: job.progressFraction)
                if let attemptID = job.attemptID {
                    Task {
                        guard dependencies.persistence.ownerProfileID != nil else { return }
                        var result = try? await repository.cancelAttempt(id: attemptID)
                        // The server can finish validation while the response
                        // to /complete is in flight. Honor a committed video.
                        if result == nil, job.stage == .canceled {
                            result = try? await repository.attempt(id: attemptID)
                        }
                        if result?.state == .succeeded, job.attemptID == attemptID, job.stage == .canceled {
                            update(job: job, stage: .succeeded, fraction: 1, reelID: result?.reelID)
                        }
                        dependencies.persistence.publications.reservationReleased()
                    }
                }
                return
            }
            update(job: job, stage: .failed, fraction: job.progressFraction)
            job.lastErrorCode = String(describing: error)
            try? dependencies.persistence.saveChanges()
            message = (error as? LocalizedError)?.errorDescription
                ?? "Publishing stopped. The saved draft can be retried."
        }
    }

    /// No part is publishable by itself. Only commit after the local movie and
    /// all its parts are verified, and the exact render is durable for retry.
    private func commitParts(
        _ parts: [RenderPart], remote: any RenderPartRepository,
        job: PublishJobRecord, attemptID: UUID, byteLength: Int64, checksum: String
    ) async throws {
        for retry in 0...1 {
            try Task.checkCancellation()
            do {
                let result = try await remote.completeUpload(
                    attemptID: attemptID, byteLength: byteLength, checksumSHA256: checksum, parts: parts
                )
                if result.state != .succeeded { try Task.checkCancellation() }
                guard result.id == attemptID, result.expectedByteLength == byteLength,
                      result.checksumSHA256 == checksum,
                      [.waitingForUpload, .validating, .succeeded].contains(result.state) else {
                    throw PublishCoordinatorError.frozenRenderMismatch
                }
                update(job: job, stage: result.state == .succeeded ? .succeeded : .validating,
                       fraction: 1, reelID: result.reelID)
                return
            } catch {
                try Task.checkCancellation()
                if case APITransportError.api(let status, _) = error, (400..<500).contains(status) {
                    throw error
                }
                if error is PublishCoordinatorError { throw error }
                if retry == 0 {
                    try await Task.sleep(for: .milliseconds(400))
                    continue
                }
                // A lost response might already have started validation. Reuse
                // the background uploader's grace period before offering retry.
                update(job: job, stage: .validating, fraction: 1)
                job.lastErrorCode = "unconfirmed_transfer"
                try dependencies.persistence.saveChanges()
            }
        }
    }

    private func prepareExactRender(
        job: PublishJobRecord,
        recipe: EditRecipe,
        attempt: PublishAttempt,
        preparation: PublishPreparation
    ) async throws -> (url: URL, byteLength: Int64, checksum: String, parts: [RenderPart]?) {
        if let relativePath = job.renderedRelativePath,
           let storedBytes = job.byteLength,
           let storedChecksum = job.checksumSHA256
        {
            let existingURL = dependencies.persistence.mediaRoot
                .appendingPathComponent(relativePath)
                .standardizedFileURL
            let root = dependencies.persistence.mediaRoot.standardizedFileURL.path + "/"
            guard existingURL.path.hasPrefix(root) else {
                throw PublishCoordinatorError.missingFrozenRender
            }
            let inspection = try await MediaFileInspector().inspectMP4(at: existingURL)
            guard inspection.byteCount == storedBytes,
                  inspection.sha256 == storedChecksum,
                  attempt.expectedByteLength.map({ $0 == storedBytes }) ?? true,
                  attempt.checksumSHA256.map({ $0 == storedChecksum }) ?? true
            else {
                throw PublishCoordinatorError.frozenRenderMismatch
            }
            update(job: job, stage: .readyToUpload, fraction: 0)
            return (existingURL, storedBytes, storedChecksum, nil)
        }

        guard attempt.expectedByteLength == nil, attempt.checksumSHA256 == nil else {
            throw PublishCoordinatorError.missingFrozenRender
        }
        // Retried pre-update attempts must still match their frozen chapter-only manifest.
        let built = try await compositions.build(
            recipe: recipe, includeEndCard: job.includesEndCard ?? true, forPublish: true
        )
        exportProgress = 0
        let destination = try await dependencies.mediaFiles.renderedURL(jobID: job.id)
        let progress: MediaExporter.ProgressHandler = { [weak self] fraction in
            await self?.recordExportProgress(fraction, preparation: preparation)
        }
        var pipeline: RenderPartUpload?
        // Fragmented AAC carries priming samples. Use the regular export
        // at the exact limit so rounding cannot push it past ten minutes.
        if built.timeline.durationMilliseconds <= FiveQLimits.maximumReelDurationMilliseconds - 100,
           let remote = repository as? any RenderPartRepository {
            // Never tail a stale file left by an interrupted preparation.
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            let upload = RenderPartUpload(repository: remote, attemptID: attempt.id) { [weak self] bytes in
                await self?.recordPartProgress(bytes, preparation: preparation)
            }
            pipeline = upload
            partTask = Task { try await upload.stage(file: destination) }
        }
        defer {
            partTask?.cancel()
            partTask = nil
        }
        let export: MediaExportResult
        do {
            export = try await exporter.export(
                built, to: destination, overwrite: true, streaming: pipeline != nil,
                progressHandler: progress,
                segmentHandler: { [pipeline] length, closed in
                    pipeline?.didWrite(byteLength: length, closed: closed)
                }
            )
        } catch {
            guard pipeline != nil, !Task.isCancelled, !(error is CancellationError) else { throw error }
            // The system exporter still covers sources unsupported by the
            // fragment writer. Stop reading before replacing its output.
            partTask?.cancel()
            _ = await partTask?.result
            partTask = nil
            pipeline = nil
            job.stagedBytes = 0
            export = try await exporter.export(built, to: destination, overwrite: true, progressHandler: progress)
        }
        try Task.checkCancellation()
        job.renderedRelativePath = destination.path.replacingOccurrences(
            of: dependencies.persistence.mediaRoot.path + "/",
            with: ""
        )
        job.byteLength = export.container.byteCount
        job.checksumSHA256 = export.container.sha256
        // Persist the transfer handoff before committing anything remotely.
        // A relaunch can reconcile the attempt or recover via the full PUT.
        job.stage = pipeline == nil ? .readyToUpload : .uploading
        job.progressFraction = 0
        try dependencies.persistence.saveChanges()
        var parts: [RenderPart]?
        if let pipeline, let partTask {
            await pipeline.finish(byteLength: export.container.byteCount, checksumSHA256: export.container.sha256)
            // In the background prefer the existing durable URLSession, which
            // can continue transferring after the finite preparation grant.
            let background = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { _ in partTask.cancel() }
            defer { NotificationCenter.default.removeObserver(background) }
            if UIApplication.shared.applicationState == .background { partTask.cancel() }
            parts = try? await partTask.value
            try Task.checkCancellation()
        }
        return (destination, export.container.byteCount, export.container.sha256, parts)
    }

    private func update(job: PublishJobRecord, stage: PublishJobStage, fraction: Double, reelID: UUID? = nil) {
        guard dependencies.persistence.ownerProfileID != nil else { return }
        if stage == .succeeded { job.publishedReelID = reelID }
        job.stage = stage
        if stage != .failed { job.lastErrorCode = nil }
        job.progressFraction = fraction
        job.updatedAt = .now
        try? dependencies.persistence.saveChanges()
        if stage == .exporting { exportProgress = fraction }
        if !job.isPreparing { dependencies.persistence.publications.changed(job) }
    }

    private func recordExportProgress(_ exportFraction: Double, preparation: PublishPreparation) {
        // Retrying reuses the job ID, so identify the export by its preparation.
        guard activePreparation === preparation, stage == .exporting, exportFraction.isFinite else { return }
        let clamped = min(max(exportFraction, 0), 1)
        exportProgress = max(exportProgress, clamped)
    }

    private func recordPartProgress(_ bytes: Int64, preparation: PublishPreparation) {
        guard activePreparation === preparation, partTask != nil, let job = currentJob else { return }
        job.stagedBytes = max(job.stagedBytes, bytes)
        // Transient SwiftData properties don't invalidate a SwiftUI view.
        // Once the total is known, update the observable transfer ratio
        // without saving the model on every URLSession callback.
        if job.stage == .uploading, let total = job.byteLength, total > 0 {
            job.progressFraction = min(1, Double(job.stagedBytes) / Double(total))
        }
    }

}

enum PublishCoordinatorError: Error, LocalizedError {
    case expiredUploadInstruction
    case missingFrozenRender
    case frozenRenderMismatch

    var errorDescription: String? {
        switch self {
        case .expiredUploadInstruction:
            "The upload authorization expired before it could be used. Retry the saved job."
        case .missingFrozenRender:
            "The server has frozen an upload manifest, but its exact local render is missing. Start a new publish attempt."
        case .frozenRenderMismatch:
            "The saved render no longer matches the server's frozen checksum. Start a new publish attempt."
        }
    }
}
