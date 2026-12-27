import FiveQDomain
import FiveQMedia
import Foundation
import Observation

/// Owns upload reconciliation for the lifetime of the app, independently of
/// whether the creator UI is currently visible.
@MainActor
final class PublishLifecycleController {
    private let dependencies: AppDependencies
    private let repository: any PublishRepository
    private var lastUploadLeaseRenewalByJob: [UUID: Date] = [:]
    private var lastOrphanedUploadRecoveryByJob: [UUID: Date] = [:]
    private var lastProgressByJob: [UUID: ContinuousClock.Instant] = [:]
    private let uploadLeaseRenewalInterval: TimeInterval = 5 * 60
    private let orphanedUploadRecoveryInterval: TimeInterval = 60

    init(dependencies: AppDependencies, repository: (any PublishRepository)? = nil) {
        self.dependencies = dependencies
        self.repository = repository ?? dependencies.repository
    }

    /// Consumes transient URLSession delegate events. This is run as a
    /// structured task by the app root, so cancellation also removes the
    /// underlying AsyncStream subscriber.
    func monitorUploadEvents() async {
        let events = await dependencies.uploads.events()
        for await event in events {
            guard !Task.isCancelled else { return }
            await handle(event)
        }
    }

    /// Polls durable local jobs and the server. Upload completion can occur
    /// while the process is suspended, so correctness does not depend on
    /// observing a particular in-memory event.
    func monitorRecovery() async {
        while !Task.isCancelled {
            let revision = dependencies.persistence.publications.revision
            let delay = await reconcileOnce()
            // A staged upload can finish between polls without a URLSession
            // callback. Wake at the handoff without restarting the delegate.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { try? await Task.sleep(for: delay) }
                group.addTask { await self.waitForPublicationChange(since: revision) }
                _ = await group.next()
                group.cancelAll()
            }
        }
    }

    private func waitForPublicationChange(since revision: Int) async {
        let changes = Observations { self.dependencies.persistence.publications.revision }
        for await current in changes where current != revision { return }
    }

    func reconcileOnce() async -> Duration {
        guard let jobs = try? dependencies.persistence.publishJobs(needingRecoveryOnly: true) else {
            return .seconds(5)
        }
        let needsSnapshots = jobs.contains { !$0.isPreparing && $0.stage == .uploading }
        let snapshots = needsSnapshots ? await dependencies.uploads.reconcile() : []
        let snapshotsByJob = Dictionary(
            snapshots.map { ($0.publishJobID, $0) },
            uniquingKeysWith: { _, newest in newest }
        )

        for job in jobs {
            guard !Task.isCancelled, dependencies.persistence.ownerProfileID != nil else { return .seconds(5) }
            guard !job.isPreparing else { continue }
            switch job.stage {
            case .uploading:
                if let snapshot = snapshotsByJob[job.id], snapshot.phase != .completed {
                    await renewUploadLeaseIfNeeded(for: job)
                    // A delegate completion or cancellation can arrive while
                    // renewing. Never roll a newer phase back to uploading.
                    guard job.stage == .uploading, !Task.isCancelled else { continue }
                    recordProgress(
                        job, sent: snapshot.bytesSent, expected: snapshot.bytesExpected, now: ContinuousClock().now
                    )
                } else {
                    lastUploadLeaseRenewalByJob.removeValue(forKey: job.id)
                    await reconcileServerState(for: job)
                    if job.stage == .uploading {
                        await recoverOrphanedUploadIfNeeded(for: job)
                    }
                }
            case .validating:
                lastUploadLeaseRenewalByJob.removeValue(forKey: job.id)
                await reconcileServerState(for: job)
            case .failed where job.lastErrorCode == "unconfirmed_transfer":
                // A delayed storage event can confirm a lost response after
                // the draft has become retryable. Don't poll old failures forever.
                if Date.now.timeIntervalSince(job.updatedAt) < 120 {
                    await reconcileServerState(for: job)
                }
            case .draft, .exporting, .readyToUpload, .succeeded, .failed, .canceled:
                break
            }
        }
        // The usual validation completes in a few seconds. Back off if the
        // server takes longer, or if an interrupted upload needs recovery.
        let now = Date.now
        let justUploaded = jobs.contains { job in
            !job.isPreparing && job.stage == .validating && (0..<10).contains(now.timeIntervalSince(job.updatedAt))
        }
        return justUploaded ? .seconds(1) : .seconds(5)
    }

    /// A force-quit cancels iOS background URLSession tasks. On the next
    /// manual launch, a frozen waiting attempt can safely obtain a fresh URL
    /// for the same immutable manifest and resume from the persisted render.
    /// If the first PUT actually succeeded, the signed write-once condition
    /// returns 412 and the normal ambiguous-result reconciliation takes over.
    private func recoverOrphanedUploadIfNeeded(for job: PublishJobRecord) async {
        guard let attemptID = job.attemptID,
              let relativePath = job.renderedRelativePath,
              let byteLength = job.byteLength,
              let checksum = job.checksumSHA256
        else {
            update(job, stage: .failed, fraction: job.progressFraction)
            return
        }
        let lastRecovery = lastOrphanedUploadRecoveryByJob[job.id] ?? .distantPast
        guard Date.now.timeIntervalSince(lastRecovery) >= orphanedUploadRecoveryInterval else {
            return
        }
        lastOrphanedUploadRecoveryByJob[job.id] = .now

        let fileURL = dependencies.persistence.mediaRoot
            .appendingPathComponent(relativePath)
            .standardizedFileURL
        let mediaRoot = dependencies.persistence.mediaRoot.standardizedFileURL.path + "/"
        guard fileURL.path.hasPrefix(mediaRoot),
              FileManager.default.fileExists(atPath: fileURL.path)
        else {
            update(job, stage: .failed, fraction: job.progressFraction)
            job.lastErrorCode = "missing_frozen_render"
            try? dependencies.persistence.saveChanges()
            return
        }

        do {
            let response = try await repository.createUpload(
                attemptID: attemptID,
                byteLength: byteLength,
                checksumSHA256: checksum
            )
            guard job.stage == .uploading, job.attemptID == attemptID,
                  response.upload.expiresAt > .now, !Task.isCancelled,
                  dependencies.persistence.ownerProfileID != nil else { return }
            let live = await dependencies.uploads.reconcile()
            guard !live.contains(where: { $0.publishJobID == job.id && $0.phase != .completed }),
                  job.stage == .uploading, job.attemptID == attemptID,
                  !Task.isCancelled, dependencies.persistence.ownerProfileID != nil else { return }
            _ = try await dependencies.uploads.enqueue(
                fileURL: fileURL,
                instruction: response.upload,
                publishJobID: job.id
            )
        } catch is BackgroundUploadError {
            guard job.stage == .uploading, job.attemptID == attemptID,
                  !Task.isCancelled, dependencies.persistence.ownerProfileID != nil else { return }
            update(job, stage: .failed, fraction: job.progressFraction)
        } catch {
            // Server state and connectivity are polled durably. Keep the job
            // recoverable and retry with a new URL after the bounded interval.
        }
    }

    private func renewUploadLeaseIfNeeded(for job: PublishJobRecord) async {
        guard let attemptID = job.attemptID else { return }
        let lastRenewal = lastUploadLeaseRenewalByJob[job.id] ?? .distantPast
        guard Date.now.timeIntervalSince(lastRenewal) >= uploadLeaseRenewalInterval else {
            return
        }
        do {
            _ = try await repository.renewAttempt(id: attemptID)
            lastUploadLeaseRenewalByJob[job.id] = .now
        } catch {
            // Network and authentication failures are reconciled by the next
            // durable polling pass; do not cancel an active URLSession upload.
        }
    }

    func handle(_ event: BackgroundUploadEvent, now: ContinuousClock.Instant = ContinuousClock().now) async {
        let jobID: UUID
        switch event {
        case .progress(let id, let sent, let expected):
            // Throttle before fetching SwiftData records. Always accept the
            // last byte and process status changes immediately.
            guard sent > 0, expected > 0 else { return }
            if sent < expected, let last = lastProgressByJob[id],
               last.duration(to: now) < .milliseconds(250) { return }
            jobID = id
        case .queued(let id, _),
             .succeeded(let id, _),
             .failed(let id, _, _):
            lastProgressByJob[id] = nil
            jobID = id
        }
        guard let job = try? dependencies.persistence.publishJobs().first(where: { $0.id == jobID }) else {
            return
        }

        // Late delegate callbacks must not resurrect a canceled or terminal job.
        guard job.stage == .uploading else { return }
        switch event {
        case .queued:
            if job.progressFraction != 0 { update(job, stage: .uploading, fraction: 0) }
        case .progress(_, let sent, let expected):
            recordProgress(job, sent: sent, expected: expected, now: now)
        case .succeeded:
            lastOrphanedUploadRecoveryByJob.removeValue(forKey: job.id)
            update(job, stage: .validating, fraction: 1)
            await reconcileServerState(for: job)
        case .failed(_, let status, let transportCode):
            // User cancellation is confirmed by cancelAttempt. Never produce
            // an upload-failure notification from its URLSession callback.
            if transportCode == URLError.cancelled.rawValue { return }
            if status == 412 || (status == nil && transportCode != nil) {
                guard job.stage != .canceled else { return }
                if status == nil { job.lastErrorCode = "unconfirmed_transfer" }
                // A background PUT can finish at S3 while its response is lost.
                // Retrying the conditionally protected key then returns 412.
                // A transport completion without an HTTP status is ambiguous
                // for the same reason. Reconcile the durable server attempt
                // instead of treating either result as terminal failure.
                update(job, stage: .validating, fraction: 1)
                await reconcileServerState(for: job)
                return
            }
            update(job, stage: .failed, fraction: job.progressFraction)
            lastOrphanedUploadRecoveryByJob.removeValue(forKey: job.id)
            job.lastErrorCode = status.map { "http_\($0)" }
                ?? transportCode.map { "transport_\($0)" }
                ?? "upload_failed"
            try? dependencies.persistence.saveChanges()
        }
    }

    private func recordProgress(_ job: PublishJobRecord, sent: Int64, expected: Int64, now: ContinuousClock.Instant) {
        guard expected > 0 else { return }
        // A recovery snapshot can predate a more recent delegate callback.
        let fraction = min(Double(sent) / Double(expected), 1)
        guard fraction > job.progressFraction else { return }
        lastProgressByJob[job.id] = now
        update(job, stage: .uploading, fraction: fraction)
    }

    func reconcileServerState(for job: PublishJobRecord) async {
        guard let attemptID = job.attemptID else {
            update(job, stage: .failed, fraction: job.progressFraction)
            job.lastErrorCode = "missing_attempt_id"
            try? dependencies.persistence.saveChanges()
            return
        }

        let originalStage = job.stage
        let attempt = try? await repository.attempt(id: attemptID)
        guard job.stage == originalStage, job.attemptID == attemptID, !job.isPreparing,
              !Task.isCancelled, dependencies.persistence.ownerProfileID != nil else { return }
        if job.lastErrorCode == "unconfirmed_transfer",
           attempt == nil || attempt?.state == .waitingForUpload {
            // Allow delayed storage notifications a few polling cycles before
            // offering a retry against the same write-once destination.
            if job.stage == .validating, Date.now.timeIntervalSince(job.updatedAt) >= 20 {
                update(job, stage: .failed, fraction: job.progressFraction)
            }
            return
        }
        guard let attempt else { return }
        if job.includesEndCard == nil { job.includesEndCard = attempt.endCardDurationMilliseconds != nil }
        switch attempt.state {
        case .waitingForUpload:
            // The S3 event and backend transition may lag the URLSession
            // completion. Preserve the current local phase and poll again,
            // but never spin forever if a failed task event was lost and the
            // server has not lazily materialized its expired state yet.
            if attempt.leaseExpiresAt <= .now {
                await dependencies.uploads.cancel(publishJobID: job.id)
                guard job.stage.isTransferring, job.attemptID == attemptID else { return }
                update(job, stage: .failed, fraction: job.progressFraction)
                job.lastErrorCode = PublishAttemptState.expired.rawValue
                try? dependencies.persistence.saveChanges()
            }
        case .validating:
            // Keep the original validation timestamp for bounded fast polling.
            if job.stage == .validating, job.progressFraction == 1, job.lastErrorCode == nil { return }
            job.lastErrorCode = nil
            update(job, stage: .validating, fraction: 1)
        case .succeeded:
            job.publishedReelID = attempt.reelID
            update(job, stage: .succeeded, fraction: 1)
            job.lastErrorCode = nil
            try? dependencies.persistence.saveChanges()
        case .failed, .expired:
            update(job, stage: .failed, fraction: job.progressFraction)
            job.lastErrorCode = attempt.errorCode ?? attempt.state.rawValue
            try? dependencies.persistence.saveChanges()
        case .canceled:
            update(job, stage: .canceled, fraction: job.progressFraction)
            job.lastErrorCode = attempt.errorCode ?? attempt.state.rawValue
            try? dependencies.persistence.saveChanges()
        }
    }

    private func update(_ job: PublishJobRecord, stage: PublishJobStage, fraction: Double) {
        let previous = job.stage
        if stage != .uploading { lastProgressByJob[job.id] = nil }
        job.stage = stage
        job.progressFraction = min(max(fraction, 0), 1)
        job.updatedAt = .now
        try? dependencies.persistence.saveChanges()
        if previous != stage, !stage.isTransferring || previous == .failed {
            dependencies.persistence.publications.changed(job)
        }
    }
}
