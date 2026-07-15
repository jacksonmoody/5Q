import FiveQData
import FiveQDomain
import Foundation
import SwiftData

enum PublishJobStage: String, Codable, CaseIterable {
    case draft
    case exporting
    case readyToUpload
    case uploading
    case validating
    case succeeded
    case failed
    case canceled
}

@Model
final class DraftRecord {
    @Attribute(.unique) var id: UUID
    var recipeData: Data
    var createdAt: Date
    var updatedAt: Date

    init(id: UUID, recipeData: Data, createdAt: Date, updatedAt: Date) {
        self.id = id
        self.recipeData = recipeData
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

@Model
final class PublishJobRecord {
    @Attribute(.unique) var id: UUID
    var recipeID: UUID
    var attemptID: UUID?
    var stageRawValue: String
    var renderedRelativePath: String?
    var byteLength: Int64?
    var checksumSHA256: String?
    var lastErrorCode: String?
    var progressFraction: Double
    var createdAt: Date
    var updatedAt: Date

    var stage: PublishJobStage {
        get { PublishJobStage(rawValue: stageRawValue) ?? .failed }
        set { stageRawValue = newValue.rawValue }
    }

    init(id: UUID = UUID(), recipeID: UUID, stage: PublishJobStage = .draft) {
        self.id = id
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
    let container: ModelContainer
    let mediaRoot: URL

    init(inMemory: Bool = false) throws {
        let schema = Schema([DraftRecord.self, PublishJobRecord.self])
        let configuration = ModelConfiguration(
            "FiveQLocal",
            schema: schema,
            isStoredInMemoryOnly: inMemory
        )
        container = try ModelContainer(for: schema, configurations: [configuration])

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

    func save(recipe: EditRecipe) throws {
        let context = container.mainContext
        let id = recipe.id
        let descriptor = FetchDescriptor<DraftRecord>(
            predicate: #Predicate { $0.id == id }
        )
        let data = try FiveQJSON.encoder().encode(recipe)
        if let record = try context.fetch(descriptor).first {
            record.recipeData = data
            record.updatedAt = .now
        } else {
            context.insert(DraftRecord(
                id: id,
                recipeData: data,
                createdAt: recipe.createdAt,
                updatedAt: recipe.updatedAt
            ))
        }
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }

    func recipe(id: UUID) throws -> EditRecipe? {
        let descriptor = FetchDescriptor<DraftRecord>(
            predicate: #Predicate { $0.id == id }
        )
        guard let record = try container.mainContext.fetch(descriptor).first else { return nil }
        return try FiveQJSON.decoder().decode(EditRecipe.self, from: record.recipeData)
    }

    func recipes() throws -> [EditRecipe] {
        var descriptor = FetchDescriptor<DraftRecord>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 50
        return try container.mainContext.fetch(descriptor).compactMap {
            try? FiveQJSON.decoder().decode(EditRecipe.self, from: $0.recipeData)
        }
    }

    func deleteRecipe(id: UUID) throws {
        let descriptor = FetchDescriptor<DraftRecord>(
            predicate: #Predicate { $0.id == id }
        )
        if let record = try container.mainContext.fetch(descriptor).first {
            container.mainContext.delete(record)
            try container.mainContext.save()
        }
    }

    func createPublishJob(recipeID: UUID) throws -> PublishJobRecord {
        let record = PublishJobRecord(recipeID: recipeID)
        container.mainContext.insert(record)
        try container.mainContext.save()
        return record
    }

    func publishJobs(needingRecoveryOnly: Bool = false) throws -> [PublishJobRecord] {
        let descriptor = FetchDescriptor<PublishJobRecord>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        let jobs = try container.mainContext.fetch(descriptor)
        guard needingRecoveryOnly else { return jobs }
        return jobs.filter { $0.stage != .succeeded && $0.stage != .canceled }
    }

    func saveChanges() throws { try container.mainContext.save() }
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
