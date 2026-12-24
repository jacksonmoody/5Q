import FiveQData
import FiveQDomain
import Foundation
import SwiftData
import Testing
@testable import FiveQ

@MainActor
@Test("A second profile cannot open, overwrite, delete, or publish the first profile’s draft")
func draftOwnershipEnforcedByID() throws {
    let root = try LocalPersistenceController(inMemory: true)
    let ownerID = UUID()
    let first = root.scoped(to: ownerID)
    let draft = EditRecipe()
    try first.save(recipe: draft)
    let job = try first.createPublishJob(recipeID: draft.id)
    job.stage = .uploading
    try first.saveChanges()
    let jobID = job.id
    first.endSession()

    let second = root.scoped(to: UUID())
    #expect(try second.recipe(id: draft.id) == nil)
    #expect(try second.recipes().isEmpty)
    #expect(try second.publishJobs().isEmpty)
    #expect(try second.publishJobs(needingRecoveryOnly: true).isEmpty)
    try second.deleteRecipe(id: draft.id)
    #expect(throws: LocalPersistenceController.AccessError.self) {
        try second.save(recipe: EditRecipe(id: draft.id))
    }
    #expect(throws: LocalPersistenceController.AccessError.self) {
        _ = try second.createPublishJob(recipeID: draft.id)
    }
    let otherDraft = EditRecipe()
    try second.save(recipe: otherDraft)
    _ = try second.createPublishJob(recipeID: otherDraft.id)
    second.endSession()

    let returning = root.scoped(to: ownerID)
    #expect(try returning.recipes().map(\.id) == [draft.id])
    #expect(try returning.publishJobs().map(\.id) == [jobID])
    #expect(try returning.publishJobs(needingRecoveryOnly: true).first?.stage == .uploading)
    #expect(throws: LocalPersistenceController.AccessError.self) {
        try returning.deleteRecipe(id: draft.id)
    }
    let restoredJobs = try returning.publishJobs()
    let restored = try #require(restoredJobs.first)
    restored.stage = .canceled
    try returning.saveChanges()
    try returning.deleteRecipe(id: draft.id)
    #expect(try returning.recipe(id: draft.id) == nil)
    #expect(try returning.publishJobs().isEmpty)
}

@MainActor
@Test("A retake invalidates the previous frozen upload, including after reopening the editor")
func changedDraftCannotRetryPreviousRender() async throws {
    let dependencies = try AppDependencies.mock()
    let chapter = EditChapter(
        questionID: UUID(), questionText: "Where are you?",
        asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"),
        clip: ClipEdit(source: LocalMediaReference(relativePath: "imports/first.mov"), trimEndMilliseconds: 2_000)
    )
    let draft = EditRecipe(chapters: [chapter])
    try dependencies.persistence.save(recipe: draft)
    let job = try dependencies.persistence.createPublishJob(recipeID: draft.id)
    job.renderedRelativePath = "renders/first.mp4"
    job.stage = .failed
    try dependencies.persistence.saveChanges()
    let editor = CreatorModel(draftID: draft.id, dependencies: dependencies)
    await editor.load()
    #expect(editor.publisher.canRetry)
    #expect(editor.updateChapter(id: chapter.id) {
        $0.clip = ClipEdit(source: LocalMediaReference(relativePath: "imports/new.mov"), trimEndMilliseconds: 2_000)
    })
    #expect(!editor.publisher.canRetry)
    let reopened = CreatorModel(draftID: draft.id, dependencies: dependencies)
    await reopened.load()
    #expect(!reopened.publisher.canRetry)
    #expect(!reopened.publisher.isLocked)
    reopened.publisher.retry(job: job)
    #expect(!reopened.publisher.isPreparing)
    #expect(reopened.recipe.chapters.first?.clip?.source.relativePath == "imports/new.mov")
}

@MainActor
@Test("Deleting a draft cannot leave a live export, upload or validation running")
func activePublishPreventsDraftDeletion() throws {
    let dependencies = try AppDependencies.mock()
    let model = CreatorModel(draftID: nil, dependencies: dependencies)
    let draft = EditRecipe()
    try dependencies.persistence.save(recipe: draft)
    let job = try dependencies.persistence.createPublishJob(recipeID: draft.id)
    model.savedDrafts = [draft]
    for stage in [PublishJobStage.exporting, .uploading, .validating] {
        job.isPreparing = stage == .exporting
        job.stage = stage
        try dependencies.persistence.saveChanges()
        model.deleteDraft(draft)
        #expect(model.savedDrafts.count == 1)
        #expect(model.message != nil)
        #expect(try dependencies.persistence.recipe(id: draft.id) != nil)
    }
    job.stage = .canceled
    try dependencies.persistence.saveChanges()
    model.deleteDraft(draft)
    #expect(model.savedDrafts.isEmpty)
    #expect(try dependencies.persistence.recipe(id: draft.id) == nil)
}

@MainActor
@Test("Published answers never crowd an older unfinished draft out of the list")
func priorPublicationsDoNotHideSavedDrafts() async throws {
    let dependencies = try AppDependencies.mock()
    let draft = EditRecipe(updatedAt: .now.addingTimeInterval(-600))
    try dependencies.persistence.save(recipe: draft)
    for _ in 0 ..< 50 {
        let published = EditRecipe()
        try dependencies.persistence.save(recipe: published)
        let job = try dependencies.persistence.createPublishJob(recipeID: published.id)
        job.stage = .succeeded
    }
    try dependencies.persistence.saveChanges()
    let model = CreatorModel(draftID: nil, dependencies: dependencies)
    await model.load()
    #expect(model.savedDrafts.map(\.id) == [draft.id])
}

@MainActor
@Test("A delayed editor or upload callback cannot save after sign-out")
func endingDraftSessionLocksExistingReferences() throws {
    let root = try LocalPersistenceController(inMemory: true)
    let id = UUID()
    let first = root.scoped(to: id)
    let draft = EditRecipe()
    try first.save(recipe: draft)
    let job = try first.createPublishJob(recipeID: draft.id)
    first.endSession()
    #expect(try first.recipe(id: draft.id) == nil)
    #expect(try first.publishJobs().isEmpty)
    #expect(throws: LocalPersistenceController.AccessError.self) {
        try first.save(recipe: EditRecipe())
    }
    job.stage = .failed
    #expect(throws: LocalPersistenceController.AccessError.self) {
        try first.saveChanges()
    }
    let returning = root.scoped(to: id)
    #expect(try returning.recipes().count == 1)
    #expect(try returning.publishJobs().first?.stage == .draft)
}

@MainActor
@Test("Legacy drafts and related uploads require a complete server-confirmed question match")
func legacyDraftOwnershipRequiresAllQuestions() throws {
    let root = try LocalPersistenceController(inMemory: true)
    let context = root.container.mainContext
    let asker = ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex")
    let firstQuestion = UUID()
    let secondQuestion = UUID()
    let legacy = EditRecipe(chapters: [
        EditChapter(questionID: firstQuestion, questionText: "One?", asker: asker),
        EditChapter(questionID: secondQuestion, questionText: "Two?", asker: asker)
    ])
    let empty = EditRecipe()
    for draft in [legacy, empty] {
        context.insert(DraftRecord(
            id: draft.id,
            recipeData: try FiveQJSON.encoder().encode(draft),
            createdAt: draft.createdAt,
            updatedAt: draft.updatedAt
        ))
        context.insert(PublishJobRecord(recipeID: draft.id, stage: .validating))
    }
    try context.save()

    let incomplete = root.scoped(to: asker.id)
    try incomplete.adoptLegacyDrafts(answerableQuestionIDs: [firstQuestion])
    #expect(try incomplete.recipes().isEmpty)
    #expect(try incomplete.publishJobs().isEmpty)
    try incomplete.deleteRecipe(id: legacy.id)
    #expect(throws: LocalPersistenceController.AccessError.self) {
        try incomplete.save(recipe: legacy)
    }
    incomplete.endSession()

    let recipient = root.scoped(to: UUID())
    let allQuestions: Set<UUID> = [firstQuestion, secondQuestion]
    try recipient.adoptLegacyDrafts(answerableQuestionIDs: allQuestions)
    #expect(try recipient.recipes().map(\.id) == [legacy.id])
    #expect(try recipient.publishJobs(needingRecoveryOnly: true).map(\.recipeID) == [legacy.id])
    #expect(try recipient.recipe(id: empty.id) == nil)
    recipient.endSession()

    let another = root.scoped(to: UUID())
    try another.adoptLegacyDrafts(answerableQuestionIDs: allQuestions)
    #expect(try another.recipes().isEmpty)
    #expect(try another.publishJobs().isEmpty)
    #expect(try context.fetchCount(FetchDescriptor<DraftRecord>()) == 2)
    #expect(try context.fetchCount(FetchDescriptor<PublishJobRecord>()) == 2)
}
