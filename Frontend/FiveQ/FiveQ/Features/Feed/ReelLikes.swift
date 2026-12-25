import FiveQDomain
import Foundation
import Observation

/// Shared by the feed and video details for a single signed-in session.
@MainActor
@Observable
final class ReelLikes {
    private struct Change {
        var confirmed: ReelLikeResult
        var desired: Bool
        var revision: Int

        init(_ reel: Reel, revision: Int) {
            confirmed = ReelLikeResult(reelID: reel.id, liked: reel.viewerHasLiked, likeCount: reel.likeCount)
            desired = reel.viewerHasLiked
            self.revision = revision
        }
    }

    private var changes: [UUID: Change] = [:]
    private(set) var pendingIDs: Set<UUID> = []
    @ObservationIgnored private var revision = 0

    func nextRevision() -> Int {
        revision += 1
        return revision
    }

    /// A refresh started before the most recent write can still contain the old heart.
    func refresh(_ reel: Reel, requestedAt request: Int) {
        guard let change = changes[reel.id], change.revision < request,
              !pendingIDs.contains(reel.id) else { return }
        changes[reel.id] = Change(reel, revision: request)
    }

    func applying(to reels: [Reel]) -> [Reel] {
        changes.isEmpty ? reels : reels.map { applying(to: $0) }
    }

    func applying(to reel: Reel) -> Reel {
        guard let change = changes[reel.id] else { return reel }
        let delta = change.confirmed.liked == change.desired ? 0 : (change.desired ? 1 : -1)
        return reel.updatingEngagement(
            likeCount: max(0, change.confirmed.likeCount + delta),
            viewerHasLiked: change.desired
        )
    }

    func toggle(_ reel: Reel, using repository: any EngagementRepository) async throws {
        let id = reel.id
        changes[id, default: Change(reel, revision: revision)].desired.toggle()
        // Show every tap immediately, but let only one request per video run at a time.
        guard pendingIDs.insert(id).inserted else { return }
        defer {
            changes[id]?.revision = nextRevision()
            pendingIDs.remove(id)
        }

        while let target = changes[id]?.desired {
            let key = UUID()
            do {
                let result = try await EngagementRetry.once {
                    try await repository.setLiked(reelID: id, liked: target, idempotencyKey: key)
                }
                guard result.reelID == id, result.liked == target else { throw URLError(.badServerResponse) }
                changes[id]?.confirmed = result
                if changes[id]?.desired == target { return }
            } catch {
                // An earlier request could have succeeded despite a lost response.
                // Send the newer intent explicitly even if it matches the old count.
                if !(error is CancellationError), changes[id]?.desired != target { continue }
                if let confirmed = changes[id]?.confirmed { changes[id]?.desired = confirmed.liked }
                throw error
            }
        }
    }
}
