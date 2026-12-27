import FiveQDomain
import FiveQMedia
import Foundation

/// One immutable composition per editor, handed off with its publish job.
/// Each player and the exporter still create their own playback/reader state.
@MainActor
final class DraftCompositionCache {
    private struct Key: Equatable {
        let ownerID: UUID
        let recipeID: UUID
        let version: Int
        // Imports and retakes have unique file paths. Include all edits,
        // including the cover, even though scrubbing ignores cover changes.
        let chapters: [EditChapter]
        let includeEndCard: Bool
    }

    private let builder: MediaCompositionBuilder
    private let persistence: LocalPersistenceController
    private var entry: (key: Key, task: Task<BuiltMediaComposition, Error>)?
    private var publishing: Key?

    init(builder: MediaCompositionBuilder, persistence: LocalPersistenceController) {
        self.builder = builder
        self.persistence = persistence
    }

    /// Start local work while the server reserves the questions. This does
    /// not export a file or transfer media before the attempt is accepted.
    @discardableResult
    func prepare(
        recipe: EditRecipe, includeEndCard: Bool = true, forPublish: Bool = false
    ) throws -> Task<BuiltMediaComposition, Error> {
        try Task.checkCancellation()
        guard let ownerID = persistence.ownerProfileID else {
            cancel()
            throw LocalPersistenceController.AccessError.signedOut
        }
        let key = Key(ownerID: ownerID, recipeID: recipe.id, version: recipe.version,
                      chapters: recipe.chapters, includeEndCard: includeEndCard)
        // A delayed editor request must not evict the accepted edit while the
        // editor is dismissing. Only the server can change its ending.
        if forPublish { publishing = key }
        else if let publishing, publishing != key { throw CancellationError() }
        if let entry, entry.key == key { return entry.task }
        entry?.task.cancel()
        let task = Task { [builder] in
            try Task.checkCancellation()
            let built = try await builder.build(recipe: recipe, includeEndCard: includeEndCard)
            try Task.checkCancellation()
            return built
        }
        entry = (key, task)
        return task
    }

    func build(
        recipe: EditRecipe, includeEndCard: Bool = true, forPublish: Bool = false
    ) async throws -> BuiltMediaComposition {
        let task = try prepare(recipe: recipe, includeEndCard: includeEndCard, forPublish: forPublish)
        let built: BuiltMediaComposition
        do {
            built = try await task.value
        } catch {
            if entry?.task == task { entry = nil }
            throw error
        }
        // Leaving the editor must not cancel the same work needed by Publish.
        try Task.checkCancellation()
        guard entry?.task == task, entry?.key.ownerID == persistence.ownerProfileID else { throw CancellationError() }
        return built
    }

    func finishPublishing() {
        publishing = nil
    }

    func cancel() {
        entry?.task.cancel()
        entry = nil
        publishing = nil
    }

    isolated deinit { entry?.task.cancel() }
}
