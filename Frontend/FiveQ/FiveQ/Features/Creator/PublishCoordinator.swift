import FiveQDomain
import FiveQMedia
import Foundation
import Observation

@MainActor
@Observable
final class PublishCoordinator {
    private(set) var activeJobID: UUID?
    private(set) var stage: PublishJobStage?
    private(set) var progressFraction = 0.0
    private(set) var message: String?
    private(set) var recoveryJobs: [PublishJobRecord] = []

    private let dependencies: AppDependencies
    private var activeTask: Task<Void, Never>?

    init(dependencies: AppDependencies) { self.dependencies = dependencies }

    func loadRecoveryJobs() async {
        recoveryJobs = (try? dependencies.persistence.publishJobs(needingRecoveryOnly: true)) ?? []
    }

    func publish(recipe: EditRecipe) {
        guard activeTask == nil else { return }
        activeTask = Task {
            do {
                _ = try MediaTimelineBuilder.build(for: recipe)
                try dependencies.persistence.save(recipe: recipe)
                let job = try dependencies.persistence.createPublishJob(recipeID: recipe.id)
                await performPublish(job: job, recipe: recipe, existingAttemptID: nil)
            } catch {
                message = (error as? LocalizedError)?.errorDescription
                    ?? "The video could not be prepared."
            }
            activeTask = nil
            await loadRecoveryJobs()
        }
    }

    func retry(job: PublishJobRecord) {
        guard activeTask == nil else { return }
        activeTask = Task {
            defer { activeTask = nil }
            guard let recipe = try? dependencies.persistence.recipe(id: job.recipeID) else {
                message = "The saved edit recipe is missing."
                return
            }
            await performPublish(job: job, recipe: recipe, existingAttemptID: job.attemptID)
            await loadRecoveryJobs()
        }
    }

    func cancel() {
        guard let jobID = activeJobID else { return }
        activeTask?.cancel()
        Task { await dependencies.mediaExporter.cancel() }
        Task { await dependencies.uploads.cancel(publishJobID: jobID) }
        if let job = try? dependencies.persistence.publishJobs().first(where: { $0.id == jobID }),
           let attemptID = job.attemptID
        {
            Task { _ = try? await dependencies.repository.cancelAttempt(id: attemptID) }
        }
        ContinuedProcessingRegistry.shared.complete(jobID: jobID, success: false)
        stage = .canceled
    }

    func cancel(job: PublishJobRecord) {
        guard job.stage == .uploading || job.stage == .validating else { return }
        Task {
            await dependencies.uploads.cancel(publishJobID: job.id)
            if let attemptID = job.attemptID {
                do {
                    let attempt = try await dependencies.repository.cancelAttempt(id: attemptID)
                    if attempt.state == .succeeded {
                        update(job: job, stage: .succeeded, fraction: 1)
                    } else {
                        update(job: job, stage: .canceled, fraction: job.progressFraction)
                    }
                } catch {
                    if let attempt = try? await dependencies.repository.attempt(id: attemptID),
                       attempt.state == .succeeded
                    {
                        update(job: job, stage: .succeeded, fraction: 1)
                    } else {
                        message = "Cancellation could not be confirmed. The job remains recoverable."
                    }
                }
            } else {
                update(job: job, stage: .canceled, fraction: job.progressFraction)
            }
            await loadRecoveryJobs()
        }
    }

    private func performPublish(
        job: PublishJobRecord,
        recipe: EditRecipe,
        existingAttemptID: UUID?
    ) async {
        activeJobID = job.id
        defer { activeJobID = nil }
        var exportLeaseRenewalTask: Task<Void, Never>?
        defer { exportLeaseRenewalTask?.cancel() }
        message = nil
        let progress = Progress(totalUnitCount: 100)
        do {
            _ = ContinuedProcessingRegistry.shared.submit(
                jobID: job.id,
                progress: progress,
                onCancel: { [weak self] in self?.cancel() }
            )

            let manifests = recipe.chapters.enumerated().map {
                PublishChapterManifest(position: $0.offset + 1, chapter: $0.element)
            }
            let attempt: PublishAttempt
            if let existingAttemptID {
                let existing = try await dependencies.repository.attempt(id: existingAttemptID)
                switch existing.state {
                case .failed, .expired:
                    attempt = try await dependencies.repository.retryAttempt(id: existingAttemptID)
                case .canceled:
                    attempt = try await dependencies.repository.createAttempt(
                        chapters: manifests,
                        idempotencyKey: UUID()
                    )
                    job.attemptID = attempt.id
                    try dependencies.persistence.saveChanges()
                case .waitingForUpload:
                    if existing.leaseExpiresAt <= .now {
                        // Some servers materialize expiry lazily. A fresh
                        // attempt can safely reacquire leases that are already
                        // expired without depending on that transition.
                        attempt = try await dependencies.repository.createAttempt(
                            chapters: manifests,
                            idempotencyKey: UUID()
                        )
                        job.attemptID = attempt.id
                        try dependencies.persistence.saveChanges()
                    } else {
                        attempt = try await dependencies.repository.renewAttempt(id: existingAttemptID)
                    }
                case .validating, .succeeded:
                    await reconcileValidation(job)
                    ContinuedProcessingRegistry.shared.complete(jobID: job.id, success: true)
                    return
                }
            } else {
                attempt = try await dependencies.repository.createAttempt(
                    chapters: manifests,
                    idempotencyKey: job.id
                )
                job.attemptID = attempt.id
                try dependencies.persistence.saveChanges()
            }

            update(job: job, stage: .exporting, fraction: 0.1)
            progress.completedUnitCount = 10
            exportLeaseRenewalTask = Task { [publishing = dependencies.repository] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(5 * 60))
                        guard !Task.isCancelled else { return }
                        _ = try await publishing.renewAttempt(id: attempt.id)
                    } catch is CancellationError {
                        return
                    } catch {
                        // A later explicit renewal and the durable recovery
                        // path reconcile transient network failures.
                    }
                }
            }
            let prepared = try await prepareExactRender(
                job: job,
                recipe: recipe,
                attempt: attempt,
                progress: progress
            )
            exportLeaseRenewalTask?.cancel()
            exportLeaseRenewalTask = nil

            _ = try await dependencies.repository.renewAttempt(id: attempt.id)
            let upload = try await dependencies.repository.createUpload(
                attemptID: attempt.id,
                byteLength: prepared.byteLength,
                checksumSHA256: prepared.checksum
            )
            guard upload.upload.expiresAt > .now else {
                throw PublishCoordinatorError.expiredUploadInstruction
            }
            _ = try await dependencies.uploads.enqueue(
                fileURL: prepared.url,
                instruction: upload.upload,
                publishJobID: job.id
            )
            progress.completedUnitCount = 100
            update(job: job, stage: .uploading, fraction: 1)
            ContinuedProcessingRegistry.shared.complete(jobID: job.id, success: true)
            message = "Export finished. Upload continues in the background."
        } catch is CancellationError {
            update(job: job, stage: .canceled, fraction: job.progressFraction)
            ContinuedProcessingRegistry.shared.complete(jobID: job.id, success: false)
        } catch {
            update(job: job, stage: .failed, fraction: job.progressFraction)
            job.lastErrorCode = String(describing: error)
            try? dependencies.persistence.saveChanges()
            ContinuedProcessingRegistry.shared.complete(jobID: job.id, success: false)
            message = (error as? LocalizedError)?.errorDescription
                ?? "Publishing stopped. The saved draft can be retried."
        }
    }

    private func prepareExactRender(
        job: PublishJobRecord,
        recipe: EditRecipe,
        attempt: PublishAttempt,
        progress: Progress
    ) async throws -> (url: URL, byteLength: Int64, checksum: String) {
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
            progress.completedUnitCount = 80
            update(job: job, stage: .readyToUpload, fraction: 0.8)
            return (existingURL, storedBytes, storedChecksum)
        }

        guard attempt.expectedByteLength == nil, attempt.checksumSHA256 == nil else {
            throw PublishCoordinatorError.missingFrozenRender
        }
        let built = try await dependencies.compositionBuilder.build(recipe: recipe)
        progress.completedUnitCount = 30
        progressFraction = 0.3
        let destination = try await dependencies.mediaFiles.renderedURL(jobID: job.id)
        let export = try await dependencies.mediaExporter.export(
            built,
            to: destination,
            overwrite: true,
            progressHandler: { [weak self] fraction in
                await self?.recordExportProgress(fraction, progress: progress)
            }
        )
        try Task.checkCancellation()
        progress.completedUnitCount = 80
        update(job: job, stage: .readyToUpload, fraction: 0.8)
        job.renderedRelativePath = destination.path.replacingOccurrences(
            of: dependencies.persistence.mediaRoot.path + "/",
            with: ""
        )
        job.byteLength = export.container.byteCount
        job.checksumSHA256 = export.container.sha256
        try dependencies.persistence.saveChanges()
        return (destination, export.container.byteCount, export.container.sha256)
    }

    private func reconcileValidation(_ job: PublishJobRecord) async {
        guard let attemptID = job.attemptID,
              let attempt = try? await dependencies.repository.attempt(id: attemptID)
        else { return }
        switch attempt.state {
        case .succeeded:
            update(job: job, stage: .succeeded, fraction: 1)
        case .failed, .expired, .canceled:
            update(job: job, stage: .failed, fraction: job.progressFraction)
            job.lastErrorCode = attempt.errorCode ?? attempt.state.rawValue
            try? dependencies.persistence.saveChanges()
        case .waitingForUpload, .validating:
            break
        }
    }

    private func update(job: PublishJobRecord, stage: PublishJobStage, fraction: Double) {
        job.stage = stage
        job.progressFraction = fraction
        job.updatedAt = .now
        try? dependencies.persistence.saveChanges()
        self.stage = stage
        progressFraction = fraction
    }

    private func recordExportProgress(_ exportFraction: Double, progress: Progress) {
        let clamped = min(max(exportFraction, 0), 1)
        let overallFraction = 0.3 + (clamped * 0.5)
        progress.completedUnitCount = Int64((overallFraction * 100).rounded(.down))
        stage = .exporting
        progressFraction = overallFraction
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
