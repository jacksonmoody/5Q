import FiveQData
import FiveQDomain
import Foundation
import SwiftData

nonisolated enum PublishJobStage: String, Codable, CaseIterable {
    case draft
    case exporting
    case readyToUpload
    case uploading
    case validating
    case succeeded
    case failed
    case canceled

    var isTransferring: Bool { self == .uploading || self == .validating }

    var supportsRetry: Bool {
        self == .draft || self == .exporting || self == .readyToUpload || self == .failed
    }
}

@Model
final class DraftRecord {
    @Attribute(.unique) var id: UUID
    // Older stores have no owner. They stay hidden until the server confirms
    // that all the questions in a draft belong to the signed-in recipient.
    fileprivate(set) var ownerProfileID: UUID?
    var recipeData: Data
    var createdAt: Date
    var updatedAt: Date

    init(id: UUID, recipeData: Data, createdAt: Date, updatedAt: Date, ownerProfileID: UUID? = nil) {
        self.id = id
        self.ownerProfileID = ownerProfileID
        self.recipeData = recipeData
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

@Model
final class PublishJobRecord {
    @Attribute(.unique) var id: UUID
    fileprivate(set) var ownerProfileID: UUID?
    var recipeID: UUID
    var attemptID: UUID?
    // Match the confirmed post to its local cover even after relaunch.
    var publishedReelID: UUID?
    // Older attempts can predate the branded ending.
    var includesEndCard: Bool?
    var stageRawValue: String
    var renderedRelativePath: String?
    var byteLength: Int64?
    var checksumSHA256: String?
    var lastErrorCode: String?
    var progressFraction: Double
    // A second editor can open the draft while the first is exporting.
    // After relaunch, interrupted preparation is safe to retry.
    @Transient var isPreparing = false
    @Transient var stagedBytes: Int64 = 0
    var isInProgress: Bool { isPreparing || stage.isTransferring }
    var createdAt: Date
    var updatedAt: Date

    var stage: PublishJobStage {
        get { PublishJobStage(rawValue: stageRawValue) ?? .failed }
        set { stageRawValue = newValue.rawValue }
    }

    init(
        id: UUID = UUID(),
        recipeID: UUID,
        stage: PublishJobStage = .draft,
        ownerProfileID: UUID? = nil
    ) {
        self.id = id
        self.ownerProfileID = ownerProfileID
        self.recipeID = recipeID
        attemptID = nil
        stageRawValue = stage.rawValue
        renderedRelativePath = nil
        byteLength = nil
        checksumSHA256 = nil
        lastErrorCode = nil
        progressFraction = 0
        createdAt = .now
        updatedAt = .now
    }
}

@MainActor
final class LocalPersistenceController {
    enum AccessError: Error { case signedOut, unavailableDraft, publishing }

    let publications = PublicationUpdates()
    let container: ModelContainer
    let mediaRoot: URL
    private let context: ModelContext
    private(set) var ownerProfileID: UUID?

    init(inMemory: Bool = false) throws {
        let schema = Schema([DraftRecord.self, PublishJobRecord.self])
        let configuration = ModelConfiguration(
            "FiveQLocal",
            schema: schema,
            isStoredInMemoryOnly: inMemory
        )
        container = try ModelContainer(for: schema, configurations: [configuration])
        context = ModelContext(container)
        context.autosaveEnabled = false
        // Standalone previews and tests use an isolated, disposable account.
        // The production root remains locked until a profile is authenticated.
        ownerProfileID = inMemory ? UUID() : nil

        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!
        mediaRoot = support
            .appendingPathComponent("FiveQ", isDirectory: true)
            .appendingPathComponent("Media", isDirectory: true)
        try FileManager.default.createDirectory(
            at: mediaRoot,
            withIntermediateDirectories: true
        )
    }

    private init(sharing store: LocalPersistenceController, profileID: UUID) {
        container = store.container
        mediaRoot = store.mediaRoot
        context = ModelContext(store.container)
        context.autosaveEnabled = false
        ownerProfileID = profileID
    }

    /// Keep an old editor or delayed upload callback bound to its original
    /// session. It must never inherit a subsequent account's write access.
    func scoped(to profileID: UUID) -> LocalPersistenceController {
        LocalPersistenceController(sharing: self, profileID: profileID)
    }

    func endSession() {
        publications.endSession()
        ownerProfileID = nil
        context.rollback()
    }

    func adoptLegacyDrafts(answerableQuestionIDs: Set<UUID>) throws {
        guard let ownerProfileID, !answerableQuestionIDs.isEmpty else { return }
        let drafts = try context.fetch(FetchDescriptor<DraftRecord>(
            predicate: #Predicate { $0.ownerProfileID == nil }
        ))
        var confirmedIDs = Set<UUID>()
        for draft in drafts {
            guard let recipe = try? FiveQJSON.decoder().decode(EditRecipe.self, from: draft.recipeData),
                  recipe.id == draft.id, !recipe.chapters.isEmpty,
                  recipe.chapters.allSatisfy({ answerableQuestionIDs.contains($0.questionID) })
            else { continue }
            confirmedIDs.insert(draft.id)
        }
        guard !confirmedIDs.isEmpty else { return }
        let jobs = try context.fetch(FetchDescriptor<PublishJobRecord>(
            predicate: #Predicate { $0.ownerProfileID == nil }
        ))
        for draft in drafts where confirmedIDs.contains(draft.id) {
            draft.ownerProfileID = ownerProfileID
        }
        for job in jobs where confirmedIDs.contains(job.recipeID) {
            job.ownerProfileID = ownerProfileID
        }
        try saveChanges()
    }

    func save(recipe: EditRecipe) throws {
        guard let ownerProfileID else { throw AccessError.signedOut }
        let id = recipe.id
        // Look for *any* existing ID before insert. SwiftData's unique-key
        // upsert could otherwise overwrite another owner's or a legacy draft.
        let descriptor = FetchDescriptor<DraftRecord>(
            predicate: #Predicate { $0.id == id }
        )
        let data = try FiveQJSON.encoder().encode(recipe)
        if let record = try context.fetch(descriptor).first {
            guard record.ownerProfileID == ownerProfileID else { throw AccessError.unavailableDraft }
            record.recipeData = data
            record.updatedAt = .now
        } else {
            context.insert(DraftRecord(
                id: id,
                recipeData: data,
                createdAt: recipe.createdAt,
                updatedAt: recipe.updatedAt,
                ownerProfileID: ownerProfileID
            ))
        }
        try saveChanges()
    }

    private func draftRecord(id: UUID) throws -> DraftRecord? {
        guard let ownerProfileID else { return nil }
        let descriptor = FetchDescriptor<DraftRecord>(
            predicate: #Predicate { $0.id == id && $0.ownerProfileID == ownerProfileID }
        )
        return try context.fetch(descriptor).first
    }

    func recipe(id: UUID) throws -> EditRecipe? {
        guard let record = try draftRecord(id: id) else { return nil }
        return try FiveQJSON.decoder().decode(EditRecipe.self, from: record.recipeData)
    }

    // A timed-out transfer may succeed after its draft was edited again.
    // Only the original edit can supply a local preview or cover for that job.
    func recipe(forPublication job: PublishJobRecord) throws -> EditRecipe? {
        guard job.ownerProfileID == ownerProfileID, let record = try draftRecord(id: job.recipeID),
              record.updatedAt <= job.createdAt else { return nil }
        return try FiveQJSON.decoder().decode(EditRecipe.self, from: record.recipeData)
    }

    func recipes() throws -> [EditRecipe] {
        guard let ownerProfileID else { return [] }
        let descriptor = FetchDescriptor<DraftRecord>(
            predicate: #Predicate { $0.ownerProfileID == ownerProfileID },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        return try context.fetch(descriptor).compactMap {
            try? FiveQJSON.decoder().decode(EditRecipe.self, from: $0.recipeData)
        }
    }

    func deleteRecipe(id: UUID) throws {
        if let record = try draftRecord(id: id) {
            let jobs = try publishJobs().filter { $0.recipeID == id }
            guard !jobs.contains(where: \.isInProgress) else { throw AccessError.publishing }
            for job in jobs { context.delete(job) }
            context.delete(record)
            try saveChanges()
            publications.dismissResults(for: id)
        }
    }

    // Use the store's write time, not the JSON date (which loses fractions
    // of a second). Failed jobs are allowed to reuse only their original edit.
    func canRetry(_ job: PublishJobRecord) throws -> Bool {
        guard job.ownerProfileID == ownerProfileID, job.stage.supportsRetry, !job.isInProgress,
              let draft = try draftRecord(id: job.recipeID) else { return false }
        return draft.updatedAt <= job.createdAt
    }

    func createPublishJob(recipeID: UUID) throws -> PublishJobRecord {
        guard let ownerProfileID else { throw AccessError.signedOut }
        guard try draftRecord(id: recipeID) != nil else { throw AccessError.unavailableDraft }
        let record = PublishJobRecord(recipeID: recipeID, ownerProfileID: ownerProfileID)
        context.insert(record)
        try saveChanges()
        return record
    }

    func publishJobs(needingRecoveryOnly: Bool = false) throws -> [PublishJobRecord] {
        guard let ownerProfileID else { return [] }
        let descriptor = FetchDescriptor<PublishJobRecord>(
            predicate: #Predicate { $0.ownerProfileID == ownerProfileID },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        let jobs = try context.fetch(descriptor)
        guard needingRecoveryOnly else { return jobs }
        return jobs.filter { $0.stage != .succeeded && $0.stage != .canceled }
    }

    func saveChanges() throws {
        do {
            guard ownerProfileID != nil else { throw AccessError.signedOut }
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }
}

actor LocalMediaFileStore {
    private let root: URL

    init(root: URL) { self.root = root }

    func importMovie(from source: URL, recipeID: UUID) throws -> LocalMediaReference {
        let directoryName = "drafts/\(recipeID.uuidString.lowercased())"
        let directory = root.appendingPathComponent(directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let extensionName = source.pathExtension.isEmpty ? "mov" : source.pathExtension
        let filename = "\(UUID().uuidString.lowercased()).\(extensionName)"
        let destination = directory.appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: source, to: destination)
        return LocalMediaReference(
            relativePath: "\(directoryName)/\(filename)",
            originalFilename: source.lastPathComponent
        )
    }

    func renderedURL(jobID: UUID) throws -> URL {
        let directory = root.appendingPathComponent("renders", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(jobID.uuidString.lowercased()).mp4")
    }
}
