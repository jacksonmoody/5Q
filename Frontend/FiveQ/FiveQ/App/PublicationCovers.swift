import CoreGraphics
import FiveQDomain
import Foundation

/// A bounded, session-owned cache. The same filtered, framed image follows a
/// job from Answer to Me, even if its server ID arrives while decoding.
@MainActor
final class PublicationCovers {
    private let images = NSCache<NSUUID, CGImage>()
    private var requests: [UUID: Task<CGImage?, Never>] = [:]

    init() {
        images.totalCostLimit = 16 * 1_024 * 1_024
    }

    func image(for job: PublishJobRecord, in store: LocalPersistenceController) async -> CGImage? {
        guard let owner = store.ownerProfileID, owner == job.ownerProfileID else { return nil }
        let id = job.id
        if let cached = images.object(forKey: id as NSUUID) { return cached }
        if let request = requests[id] { return await request.value }
        guard let chapter = try? store.recipe(forPublication: job)?.chapters.first,
              let clip = chapter.clip, (0 ..< clip.durationMilliseconds).contains(chapter.coverFrameMilliseconds)
        else { return nil }
        let request = Task {
            let frames = await EditorFrames.images(
                clip: clip, root: store.mediaRoot,
                at: clip.trimStartMilliseconds + chapter.coverFrameMilliseconds,
                filters: [clip.filter], width: 540
            )
            guard !Task.isCancelled, owner == store.ownerProfileID else { return nil as CGImage? }
            return frames[clip.filter]
        }
        requests[id] = request
        defer { requests[id] = nil }
        guard let image = await request.value, owner == store.ownerProfileID else { return nil }
        images.setObject(image, forKey: id as NSUUID, cost: image.bytesPerRow * image.height)
        return image
    }

    func removeAll() {
        for task in requests.values { task.cancel() }
        requests.removeAll()
        images.removeAllObjects()
    }
}
