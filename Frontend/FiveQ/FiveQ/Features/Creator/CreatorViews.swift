@preconcurrency import AVFoundation
import AVKit
import CoreTransferable
import FiveQDesign
import FiveQDomain
import FiveQMedia
import Observation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import UIKit

@MainActor
@Observable
final class CreatorModel {
    static let selectionLimitMessage = "You can select up to five questions."
    static let unavailableQuestionMessage = "This question is no longer available to answer."

    var recipe: EditRecipe
    var availableQuestions: [Question] = []
    var savedDrafts: [EditRecipe] = []
    var selectedQuestionIDs: Set<UUID> = []
    var isLoading = false
    var message: String?

    var firstChapterNeedingRecordingID: UUID? {
        recipe.chapters.first { $0.clip == nil }?.id
    }

    let publisher: PublishCoordinator
    let dependencies: AppDependencies
    private let requestedDraftID: UUID?
    private let highlightedQuestionID: UUID?
    private var shouldApplyRequestedContext = true

    init(
        draftID: UUID?,
        highlightedQuestionID: UUID? = nil,
        dependencies: AppDependencies
    ) {
        requestedDraftID = draftID
        self.highlightedQuestionID = highlightedQuestionID
        self.dependencies = dependencies
        recipe = EditRecipe(id: draftID ?? UUID())
        publisher = PublishCoordinator(dependencies: dependencies)
    }

    func load() async {
        let loadRequestedContext = shouldApplyRequestedContext
        shouldApplyRequestedContext = false
        await reload(loadRequestedDraft: loadRequestedContext)
    }

    func refresh() async {
        await reload(loadRequestedDraft: false)
    }

    private func reload(loadRequestedDraft: Bool) async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            message = nil
            if loadRequestedDraft,
               let requestedDraftID,
               let saved = try dependencies.persistence.recipe(id: requestedDraftID)
            {
                recipe = saved
            }
            loadSavedDrafts()
            var page = try await dependencies.repository.answerableQuestions(
                cursor: nil,
                limit: 50
            )
            var answerable = page.items
            var seenCursors: Set<String> = []
            while let cursor = page.nextCursor, seenCursors.insert(cursor).inserted {
                page = try await dependencies.repository.answerableQuestions(
                    cursor: cursor,
                    limit: 50
                )
                answerable.append(contentsOf: page.items)
            }
            var knownIDs: Set<UUID> = []
            availableQuestions = answerable.filter {
                knownIDs.insert($0.id).inserted
                    && $0.state == .pending
                    && $0.reservedUntil.map { $0 <= .now } != false
            }
            selectedQuestionIDs.formIntersection(Set(availableQuestions.map(\.id)))
            if loadRequestedDraft, let highlightedQuestionID {
                if availableQuestions.contains(where: { $0.id == highlightedQuestionID }) {
                    selectedQuestionIDs.insert(highlightedQuestionID)
                } else {
                    message = Self.unavailableQuestionMessage
                }
            }
            await publisher.loadRecoveryJobs()
        } catch {
            message = "The creator could not load pending questions."
        }
    }

    func toggle(_ question: Question) {
        if selectedQuestionIDs.contains(question.id) {
            selectedQuestionIDs.remove(question.id)
            if message == Self.selectionLimitMessage {
                message = nil
            }
        } else if selectedQuestionIDs.count < FiveQLimits.maximumQuestionsPerReel {
            selectedQuestionIDs.insert(question.id)
            if message == Self.selectionLimitMessage {
                message = nil
            }
        } else {
            message = Self.selectionLimitMessage
        }
    }

    func decline(_ question: Question) async {
        do {
            _ = try await dependencies.repository.decline(id: question.id)
            availableQuestions.removeAll { $0.id == question.id }
            selectedQuestionIDs.remove(question.id)
            message = nil
        } catch {
            message = "The question could not be declined."
        }
    }

    func deleteDraft(_ draft: EditRecipe) {
        do {
            try dependencies.persistence.deleteRecipe(id: draft.id)
            savedDrafts.removeAll { $0.id == draft.id }
            message = nil
        } catch {
            message = "The draft could not be deleted."
        }
    }

    @discardableResult
    func createChapters() -> Bool {
        let previousRecipe = recipe
        recipe.chapters = availableQuestions
            .filter { selectedQuestionIDs.contains($0.id) }
            .map {
                EditChapter(
                    questionID: $0.id,
                    questionText: $0.text,
                    asker: $0.asker
                )
            }
        guard touchAndSave() else {
            recipe = previousRecipe
            return false
        }
        return true
    }

    func move(from offsets: IndexSet, to destination: Int) {
        let previousRecipe = recipe
        recipe.chapters.move(fromOffsets: offsets, toOffset: destination)
        if !touchAndSave() {
            recipe = previousRecipe
        }
    }

    func nextChapterNeedingRecordingID(after chapterID: UUID) -> UUID? {
        guard let index = recipe.chapters.firstIndex(where: { $0.id == chapterID }),
              index + 1 < recipe.chapters.endIndex
        else {
            return nil
        }
        return recipe.chapters[(index + 1)...].first { $0.clip == nil }?.id
    }

    @discardableResult
    func updateChapter(id: UUID, _ update: (inout EditChapter) -> Void) -> Bool {
        guard let index = recipe.chapters.firstIndex(where: { $0.id == id }) else { return false }
        let previousRecipe = recipe
        update(&recipe.chapters[index])
        guard touchAndSave() else {
            recipe = previousRecipe
            return false
        }
        return true
    }

    func importVideo(from url: URL, chapterID: UUID) async throws {
        let isTemporary = url.standardizedFileURL.path.hasPrefix(
            FileManager.default.temporaryDirectory.standardizedFileURL.path
        )
        defer {
            if isTemporary { try? FileManager.default.removeItem(at: url) }
        }
        let imported = try await dependencies.videoImporter.importVideo(from: url)
        let saved = updateChapter(id: chapterID) { chapter in
            let allowed = FiveQLimits.maximumChapterDurationMilliseconds
                - chapter.titleCardDurationMilliseconds
                - chapter.transition.durationMilliseconds
            chapter.clip = ClipEdit(
                source: imported.reference,
                trimEndMilliseconds: min(imported.durationMilliseconds, allowed),
                sourceDurationMilliseconds: imported.durationMilliseconds
            )
            chapter.coverFrameMilliseconds = min(
                chapter.coverFrameMilliseconds,
                max(0, (chapter.clip?.durationMilliseconds ?? 1) - 1)
            )
        }
        guard saved else {
            let importedURL = dependencies.persistence.mediaRoot
                .appendingPathComponent(imported.reference.relativePath)
            try? FileManager.default.removeItem(at: importedURL)
            throw CreatorWorkflowError.draftPersistenceFailed
        }
        message = nil
    }

    func publish() {
        let errors = recipe.validationErrors()
        guard errors.isEmpty else {
            message = "Every chapter needs a clip and must remain within 60 seconds."
            return
        }
        publisher.publish(recipe: recipe)
    }

    private func touchAndSave() -> Bool {
        recipe.updatedAt = .now
        do {
            try dependencies.persistence.save(recipe: recipe)
            return true
        } catch {
            message = "The draft could not be saved."
            return false
        }
    }

    private func loadSavedDrafts() {
        do {
            let completedRecipeIDs = Set(
                try dependencies.persistence.publishJobs()
                    .filter { $0.stage == .succeeded }
                    .map(\.recipeID)
            )
            savedDrafts = try dependencies.persistence.recipes()
                .filter {
                    !completedRecipeIDs.contains($0.id)
                        && $0.id != requestedDraftID
                }
        } catch {
            savedDrafts = []
        }
    }
}

@MainActor
struct CreatorView: View {
    let draftID: UUID?
    let highlightedQuestionID: UUID?
    let dependencies: AppDependencies
    @State private var model: CreatorModel
    @State private var showingPreview = false
    @State private var recordingPresentation: AnswerRecordingPresentation?
    @State private var editMode: EditMode = .inactive

    init(
        draftID: UUID?,
        highlightedQuestionID: UUID? = nil,
        dependencies: AppDependencies
    ) {
        self.draftID = draftID
        self.highlightedQuestionID = highlightedQuestionID
        self.dependencies = dependencies
        _model = State(initialValue: CreatorModel(
            draftID: draftID,
            highlightedQuestionID: highlightedQuestionID,
            dependencies: dependencies
        ))
    }

    var body: some View {
        Group {
            if model.isLoading {
                FiveQLoadingView(message: "Loading questions…")
            } else if model.recipe.chapters.isEmpty {
                questionSelection
            } else {
                editor
            }
        }
        .background(FiveQColor.canvas)
        .navigationTitle(model.recipe.chapters.isEmpty ? "Answer" : "Edit Clips")
        .task { await model.load() }
        .sheet(isPresented: $showingPreview) {
            CreatorPreviewView(
                recipe: model.recipe,
                builder: dependencies.compositionBuilder
            )
        }
        .fullScreenCover(item: $recordingPresentation) { presentation in
            AnswerRecordingView(
                model: model,
                startingChapterID: presentation.startingChapterID
            )
        }
    }

    private var questionSelection: some View {
        List {
            Section {
                HStack(alignment: .top, spacing: FiveQSpacing.medium) {
                    VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
                        Text("Build Your Next Video")
                            .font(.headline)
                            .foregroundStyle(FiveQColor.ink)
                        Text("Choose up to five questions to answer in a series of short clips.")
                            .font(.subheadline)
                            .foregroundStyle(FiveQColor.secondary)
                    }
                    Spacer(minLength: FiveQSpacing.small)
                    Text("\(model.selectedQuestionIDs.count) of \(FiveQLimits.maximumQuestionsPerReel)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(FiveQColor.action)
                }
                .padding(.vertical, FiveQSpacing.xSmall)
                ForEach(model.availableQuestions) { question in
                    let isSelected = model.selectedQuestionIDs.contains(question.id)
                    Button {
                        model.toggle(question)
                    } label: {
                        HStack(alignment: .top, spacing: FiveQSpacing.medium) {
                            FiveQAvatar(
                                imageURL: question.asker.avatarURL,
                                name: question.asker.displayName,
                                size: 38
                            )
                            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                                Text(question.text)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(FiveQColor.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text("@\(question.asker.handle)")
                                    .font(.caption)
                                    .foregroundStyle(FiveQColor.secondary)
                            }
                            Spacer()
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(isSelected ? FiveQColor.action : FiveQColor.secondary)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .fiveQListRow(emphasis: isSelected)
                    .accessibilityValue(isSelected ? "Selected" : "Not selected")
                    .accessibilityHint("Double tap to \(isSelected ? "remove" : "add") this question.")
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button("Decline", role: .destructive) {
                            Task { await model.decline(question) }
                        }
                        .accessibilityLabel("Decline question from \(question.asker.displayName)")
                    }
                }
                if model.availableQuestions.isEmpty {
                    FiveQEmptyStateView(
                        title: "No Questions Waiting",
                        message: "Questions from followers appear here.",
                        systemImage: "questionmark.bubble"
                    )
                    .listRowBackground(Color.clear)
                }
            }
            if !model.savedDrafts.isEmpty {
                Section {
                    ForEach(model.savedDrafts) { draft in
                        NavigationLink(value: FiveQRoute.creator(draft.id)) {
                            SavedDraftRow(draft: draft)
                        }
                        .fiveQListRow()
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button("Delete", role: .destructive) {
                                model.deleteDraft(draft)
                            }
                            .accessibilityLabel("Delete draft")
                        }
                    }
                } header: {
                    FiveQSectionHeader("Saved Drafts", message: "Pick up where you left off.")
                }
            }
            if let message = model.message {
                FiveQInlineNotice(
                    message: message,
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .orange
                )
                .listRowBackground(Color.clear)
            }
        }
        .fiveQScreenBackground()
        .refreshable { await model.refresh() }
        .safeAreaInset(edge: .bottom) {
            Button("Record Answer") {
                if model.createChapters() {
                    startRecordingMissingAnswers()
                }
            }
            .frame(maxWidth: .infinity)
            .fiveQPrimaryAction()
            .disabled(model.selectedQuestionIDs.isEmpty)
            .padding(.horizontal, FiveQSpacing.medium)
            .padding(.top, FiveQSpacing.small)
            .padding(.bottom, FiveQSpacing.medium)
        }
    }

    private var editor: some View {
        List {
            Section {
                ForEach(Array(model.recipe.chapters.enumerated()), id: \.element.id) { index, chapter in
                    NavigationLink {
                        ChapterEditorView(chapterID: chapter.id, model: model)
                    } label: {
                        HStack(alignment: .top, spacing: FiveQSpacing.medium) {
                            Text("\(index + 1)")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(FiveQColor.action)
                                .frame(width: 32, height: 32)
                                .background(FiveQColor.wash, in: .circle)
                            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                                Text(chapter.questionText)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(FiveQColor.ink)
                                    .lineLimit(3)
                                HStack(spacing: FiveQSpacing.xSmall) {
                                    Image(
                                        systemName: chapter.clip == nil
                                            ? "exclamationmark.circle"
                                            : "checkmark.circle.fill"
                                    )
                                    Text(
                                        chapter.clip == nil
                                            ? "Clip Needed"
                                            : "\(Double(chapter.totalDurationMilliseconds) / 1_000, format: .number.precision(.fractionLength(1))) seconds"
                                    )
                                }
                                .font(.caption)
                                .foregroundStyle(chapter.clip == nil ? .orange : FiveQColor.secondary)
                                .accessibilityElement(children: .combine)
                            }
                        }
                        .padding(.vertical, FiveQSpacing.xSmall)
                    }
                    .fiveQListRow()
                }
                .onMove(perform: model.move)
            }

            if let message = model.message ?? model.publisher.message {
                Section {
                    FiveQInlineNotice(
                        message: message,
                        systemImage: "exclamationmark.triangle.fill",
                        tint: .orange
                    )
                }
                .listRowBackground(Color.clear)
            }
            if let stage = model.publisher.stage {
                Section("Publishing") {
                    ProgressView(value: model.publisher.progressFraction)
                        .tint(FiveQColor.action)
                    HStack {
                        Text(stage.displayName)
                        Spacer()
                        Text(model.publisher.progressFraction, format: .percent.precision(.fractionLength(0)))
                            .foregroundStyle(FiveQColor.secondary)
                    }
                    .font(.subheadline)
                    if model.publisher.activeJobID != nil {
                        Button("Cancel", role: .destructive) { model.publisher.cancel() }
                    }
                }
            }
            if !model.publisher.recoveryJobs.isEmpty {
                Section("Recovery") {
                    ForEach(model.publisher.recoveryJobs) { job in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(job.stage.displayName)
                                    .font(.subheadline.weight(.medium))
                                Text(
                                    job.updatedAt,
                                    format: .relative(
                                        presentation: .numeric,
                                        unitsStyle: .abbreviated
                                    )
                                )
                                    .font(.caption)
                                    .foregroundStyle(FiveQColor.secondary)
                            }
                            Spacer()
                            if job.stage == .failed || job.stage == .exporting || job.stage == .readyToUpload {
                                Button("Retry") { model.publisher.retry(job: job) }
                            } else if job.stage == .uploading || job.stage == .validating {
                                Button("Cancel", role: .destructive) {
                                    model.publisher.cancel(job: job)
                                }
                            }
                        }
                    }
                }
            }
        }
        .fiveQScreenBackground()
        .environment(\.editMode, $editMode)
        .safeAreaInset(edge: .bottom) {
            reviewActions
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(editMode.isEditing ? "Done" : "Reorder") {
                    withAnimation {
                        editMode = editMode.isEditing ? .inactive : .active
                    }
                }
                .disabled(model.recipe.chapters.count < 2)
            }
        }
    }

    private var reviewActions: some View {
        HStack(spacing: FiveQSpacing.small) {
            if model.firstChapterNeedingRecordingID != nil {
                Button("Continue Recording", systemImage: "video.fill") {
                    startRecordingMissingAnswers()
                }
                .frame(maxWidth: .infinity)
                .fiveQPrimaryAction()
            } else {
                Button("Preview", systemImage: "play.rectangle") { showingPreview = true }
                    .frame(maxWidth: .infinity)
                    .fiveQSecondaryAction()
                Button("Publish", systemImage: "arrow.up.circle.fill") { model.publish() }
                    .frame(maxWidth: .infinity)
                    .fiveQPrimaryAction()
                    .disabled(
                        !model.recipe.validationErrors().isEmpty
                            || model.publisher.activeJobID != nil
                    )
            }
        }
        .padding(.horizontal, FiveQSpacing.medium)
        .padding(.top, FiveQSpacing.small)
        .padding(.bottom, FiveQSpacing.medium)
        .frame(maxWidth: .infinity)
    }

    private func startRecordingMissingAnswers() {
        guard let startingChapterID = model.firstChapterNeedingRecordingID else { return }
        editMode = .inactive
        recordingPresentation = AnswerRecordingPresentation(
            startingChapterID: startingChapterID
        )
    }
}

private struct AnswerRecordingPresentation: Identifiable {
    let id = UUID()
    let startingChapterID: UUID
}

private enum CreatorWorkflowError: Error {
    case draftPersistenceFailed
}

@MainActor
private struct AnswerRecordingView: View {
    let model: CreatorModel
    @Environment(\.dismiss) private var dismiss
    @State private var currentChapterID: UUID
    @State private var importMessage: String?

    init(model: CreatorModel, startingChapterID: UUID) {
        self.model = model
        _currentChapterID = State(initialValue: startingChapterID)
    }

    private var currentChapter: EditChapter? {
        model.recipe.chapters.first { $0.id == currentChapterID }
    }

    private var currentPosition: Int? {
        model.recipe.chapters.firstIndex { $0.id == currentChapterID }.map { $0 + 1 }
    }

    var body: some View {
        Group {
            if let chapter = currentChapter, let position = currentPosition {
                CameraRecorderView(
                    service: model.dependencies.camera,
                    prompt: CameraRecordingPrompt(
                        id: chapter.id,
                        questionText: chapter.questionText,
                        askerHandle: chapter.asker.handle,
                        position: position,
                        total: model.recipe.chapters.count
                    ),
                    notice: importMessage
                ) { url in
                    guard let url else { return true }
                    do {
                        try await model.importVideo(from: url, chapterID: chapter.id)
                        importMessage = nil
                        if let nextChapterID = model.nextChapterNeedingRecordingID(
                            after: chapter.id
                        ) {
                            currentChapterID = nextChapterID
                            return false
                        } else {
                            return true
                        }
                    } catch {
                        importMessage = "The response could not be saved. Record it again to continue."
                        return false
                    }
                }
            } else {
                Color.black
                    .ignoresSafeArea()
                    .task { dismiss() }
            }
        }
    }
}

private struct SavedDraftRow: View {
    let draft: EditRecipe

    var body: some View {
        HStack(spacing: FiveQSpacing.medium) {
            Image(systemName: "film.stack")
                .font(.body.weight(.semibold))
                .foregroundStyle(FiveQColor.action)
                .frame(width: 42, height: 42)
                .background(FiveQColor.wash, in: .rect(cornerRadius: FiveQRadius.small))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(FiveQColor.ink)

                Text(updatedText)
                    .font(.caption)
                    .foregroundStyle(FiveQColor.secondary)
            }

            Spacer(minLength: FiveQSpacing.small)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(FiveQColor.secondary)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var title: String {
        guard !draft.chapters.isEmpty else { return "Unfinished Video" }
        let remaining = draft.chapters.filter { $0.clip == nil }.count
        if remaining > 0 {
            return "\(remaining) Answer\(remaining == 1 ? "" : "s") Left to Record"
        }
        return "\(draft.chapters.count) Answer\(draft.chapters.count == 1 ? "" : "s") Ready to Review"
    }

    private var updatedText: String {
        let relativeDate = draft.updatedAt.formatted(
            .relative(presentation: .numeric, unitsStyle: .abbreviated)
        )
        return "Updated \(relativeDate)"
    }
}

@MainActor
private struct ChapterEditorView: View {
    let chapterID: UUID
    let model: CreatorModel
    @State private var photoItem: PhotosPickerItem?
    @State private var cameraPrompt: CameraRecordingPrompt?
    @State private var isImporting = false
    @State private var importMessage: String?

    private var chapter: EditChapter? {
        model.recipe.chapters.first { $0.id == chapterID }
    }

    var body: some View {
        Form {
            if let chapter {
                Section("Video Response") {
                    Button {
                        cameraPrompt = recordingPrompt
                    } label: {
                        Label(
                            chapter.clip == nil ? "Record Answer" : "Retake Answer",
                            systemImage: "video"
                        )
                    }
                    PhotosPicker(selection: $photoItem, matching: .videos) {
                        Label(chapter.clip == nil ? "Import Answer" : "Replace Answer", systemImage: "photo.on.rectangle")
                    }
                    .disabled(isImporting)
                    if isImporting {
                        ProgressView("Importing video…")
                    }
                    if let importMessage {
                        Text(importMessage).font(.footnote).foregroundStyle(.red)
                    }
                    if let clip = chapter.clip {
                        let maximumClipDuration = FiveQLimits.maximumChapterDurationMilliseconds
                            - chapter.titleCardDurationMilliseconds
                            - chapter.transition.durationMilliseconds
                        let trimEndUpperBound = clip.trimEndUpperBound(
                            maximumClipDurationMilliseconds: maximumClipDuration
                        )
                        Picker("Filter", selection: bindingClip(\.filter, default: .normal)) {
                            ForEach(VideoFilter.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                        }
                        Slider(
                            value: millisecondsClipBinding(\.trimStartMilliseconds),
                            in: 0 ... Double(max(0, clip.trimEndMilliseconds - 100)),
                            step: 100
                        )
                        .accessibilityLabel("Trim start")
                        .accessibilityValue(
                            "\(Double(clip.trimStartMilliseconds) / 1_000, format: .number.precision(.fractionLength(1))) seconds"
                        )
                        Slider(
                            value: millisecondsClipBinding(\.trimEndMilliseconds),
                            in: Double(clip.trimStartMilliseconds + 100) ... Double(
                                max(clip.trimStartMilliseconds + 100, trimEndUpperBound)
                            ),
                            step: 100
                        )
                        .accessibilityLabel("Trim end")
                        .accessibilityValue(
                            "\(Double(clip.trimEndMilliseconds) / 1_000, format: .number.precision(.fractionLength(1))) seconds"
                        )
                        Picker("Crop", selection: cropPresetBinding) {
                            Text("Full Frame").tag(0)
                            Text("Centered 4:5").tag(1)
                            Text("Centered Square").tag(2)
                        }
                        Slider(
                            value: millisecondsBinding(\.coverFrameMilliseconds),
                            in: 0 ... Double(max(0, clip.durationMilliseconds - 1)),
                            step: 100
                        )
                        .accessibilityLabel("Cover frame")
                        .accessibilityValue(
                            "\(Double(chapter.coverFrameMilliseconds) / 1_000, format: .number.precision(.fractionLength(1))) seconds"
                        )
                        Text(
                            "Cover frame at \(Double(chapter.coverFrameMilliseconds) / 1_000, format: .number.precision(.fractionLength(1)))s"
                        )
                        .font(.caption)
                    }
                }

                Section("Title Card") {
                    TitleCardPreview(chapter: chapter)
                    Picker("Theme", selection: binding(\.theme, default: .dark)) {
                        ForEach(TitleCardTheme.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    if chapter.theme == .accent {
                        TransitionAccentColorPicker(
                            selection: transitionAccentColorBinding
                        )
                    }
                    VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                        HStack {
                            Text("Duration")
                            Spacer()
                            Text(
                                "\(Double(chapter.titleCardDurationMilliseconds) / 1_000, format: .number.precision(.fractionLength(1))) s"
                            )
                            .foregroundStyle(FiveQColor.secondary)
                            .monospacedDigit()
                        }
                        .font(.subheadline)

                        Slider(
                            value: millisecondsBinding(\.titleCardDurationMilliseconds),
                            in: 2_500 ... 5_000,
                            step: 100
                        )
                        .accessibilityLabel("Title card duration")
                        .accessibilityValue(
                            "\(Double(chapter.titleCardDurationMilliseconds) / 1_000, format: .number.precision(.fractionLength(1))) seconds"
                        )
                    }
                }

                Section("Transition") {
                    Picker("Style", selection: binding(\.transition, default: .cut)) {
                        ForEach(ChapterTransition.allCases, id: \.self) { Text(transitionLabel($0)).tag($0) }
                    }
                    if chapter.transition == .colorDip && chapter.theme != .accent {
                        TransitionAccentColorPicker(
                            selection: transitionAccentColorBinding
                        )
                    }
                }

            }
        }
        .fiveQScreenBackground()
        .navigationTitle(chapter?.questionText ?? "Question")
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                isImporting = true
                importMessage = nil
                defer {
                    isImporting = false
                    photoItem = nil
                }
                do {
                    guard let movie = try await item.loadTransferable(type: TransferMovie.self) else {
                        importMessage = "The selected video was not available from iCloud."
                        return
                    }
                    try Task.checkCancellation()
                    try await model.importVideo(from: movie.url, chapterID: chapterID)
                } catch is CancellationError {
                    return
                } catch {
                    importMessage = "The selected movie could not be imported."
                }
            }
        }
        .sheet(item: $cameraPrompt) { prompt in
            CameraRecorderView(
                service: model.dependencies.camera,
                prompt: prompt,
                notice: importMessage
            ) { url in
                guard let url else { return true }
                do {
                    try await model.importVideo(from: url, chapterID: chapterID)
                    importMessage = nil
                    return true
                } catch {
                    importMessage = "The response could not be saved. Record it again to continue."
                    return false
                }
            }
        }
    }

    private var recordingPrompt: CameraRecordingPrompt? {
        guard let chapter,
              let index = model.recipe.chapters.firstIndex(where: { $0.id == chapter.id })
        else {
            return nil
        }
        return CameraRecordingPrompt(
            id: chapter.id,
            questionText: chapter.questionText,
            askerHandle: chapter.asker.handle,
            position: index + 1,
            total: model.recipe.chapters.count
        )
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<EditChapter, Value>, default value: Value) -> Binding<Value> {
        Binding(
            get: { chapter?[keyPath: keyPath] ?? value },
            set: { newValue in model.updateChapter(id: chapterID) { $0[keyPath: keyPath] = newValue } }
        )
    }

    private func bindingClip<Value>(_ keyPath: WritableKeyPath<ClipEdit, Value>, default value: Value) -> Binding<Value> {
        Binding(
            get: { chapter?.clip?[keyPath: keyPath] ?? value },
            set: { newValue in
                model.updateChapter(id: chapterID) { chapter in
                    chapter.clip?[keyPath: keyPath] = newValue
                }
            }
        )
    }

    private func millisecondsBinding(_ keyPath: WritableKeyPath<EditChapter, Int>) -> Binding<Double> {
        Binding(
            get: { Double(chapter?[keyPath: keyPath] ?? 0) },
            set: { value in model.updateChapter(id: chapterID) { $0[keyPath: keyPath] = Int(value) } }
        )
    }

    private func millisecondsClipBinding(_ keyPath: WritableKeyPath<ClipEdit, Int>) -> Binding<Double> {
        Binding(
            get: { Double(chapter?.clip?[keyPath: keyPath] ?? 0) },
            set: { value in
                model.updateChapter(id: chapterID) { chapter in
                    chapter.clip?[keyPath: keyPath] = Int(value)
                    if let duration = chapter.clip?.durationMilliseconds {
                        chapter.coverFrameMilliseconds = min(
                            max(0, chapter.coverFrameMilliseconds),
                            max(0, duration - 1)
                        )
                    }
                }
            }
        )
    }

    private var cropPresetBinding: Binding<Int> {
        Binding(
            get: {
                guard let crop = chapter?.clip?.crop else { return 0 }
                if crop.width == 1 && crop.height == 1 { return 0 }
                if crop.width == crop.height { return 2 }
                return 1
            },
            set: { preset in
                let crop: NormalizedCrop = switch preset {
                case 1: .init(x: 0.1, y: 0, width: 0.8, height: 1)
                case 2: .init(x: 0, y: 0.21875, width: 1, height: 0.5625)
                default: .fullFrame
                }
                model.updateChapter(id: chapterID) { $0.clip?.crop = crop }
            }
        )
    }

    private var transitionAccentColorBinding: Binding<Color> {
        Binding(
            get: {
                let accent = chapter?.transitionAccentColor ?? .fiveQBlue
                return accent.swiftUIColor
            },
            set: { color in
                let resolved = UIColor(color).resolvedColor(
                    with: UITraitCollection(userInterfaceStyle: .light)
                )
                var red: CGFloat = 0
                var green: CGFloat = 0
                var blue: CGFloat = 0
                var alpha: CGFloat = 0
                guard resolved.getRed(
                    &red,
                    green: &green,
                    blue: &blue,
                    alpha: &alpha
                ) else {
                    return
                }
                let accent = TransitionAccentColor(
                    red: Self.colorByte(red),
                    green: Self.colorByte(green),
                    blue: Self.colorByte(blue)
                )
                model.updateChapter(id: chapterID) {
                    $0.transitionAccentColor = accent
                }
            }
        )
    }

    private static func colorByte(_ component: CGFloat) -> UInt8 {
        UInt8(clamping: Int((min(max(component, 0), 1) * 255).rounded()))
    }

    private func transitionLabel(_ transition: ChapterTransition) -> String {
        switch transition {
        case .cut: "Cut"
        case .crossfade: "Crossfade"
        case .colorDip: "Color Dip"
        }
    }
}

private struct TransitionAccentColorPicker: View {
    @Binding var selection: Color

    var body: some View {
        ColorPicker(
            "Color",
            selection: $selection,
            supportsOpacity: false
        )
    }
}

#Preview("Transition Accent Color") {
    Form {
        Section("Transition") {
            TransitionAccentColorPicker(
                selection: .constant(
                    Color(
                        .sRGB,
                        red: TransitionAccentColor.fiveQBlue.redComponent,
                        green: TransitionAccentColor.fiveQBlue.greenComponent,
                        blue: TransitionAccentColor.fiveQBlue.blueComponent,
                        opacity: 1
                    )
                )
            )
        }
    }
}

#Preview("Accent Title Card") {
    let accent = TransitionAccentColor(red: 244, green: 196, blue: 84)
    let chapter = EditChapter(
        questionID: UUID(),
        questionText: "What made you smile today?",
        asker: ProfileSummary(
            id: UUID(),
            handle: "maya",
            displayName: "Maya"
        ),
        theme: .accent,
        transition: .colorDip,
        transitionAccentColor: accent
    )

    Form {
        Section("Title Card") {
            TitleCardPreview(chapter: chapter)
            TransitionAccentColorPicker(
                selection: .constant(accent.swiftUIColor)
            )
            Text("Used for the title card and color dip between answers.")
                .font(.caption)
                .foregroundStyle(FiveQColor.secondary)
        }
    }
}

private struct TitleCardPreview: View {
    let chapter: EditChapter
    var body: some View {
        ZStack {
            background
            VStack(spacing: 8) {
                Text(chapter.questionText).font(.headline).multilineTextAlignment(.center)
                Text("@\(chapter.asker.handle)").font(.caption)
            }
            .padding()
            .foregroundStyle(foreground)
        }
        .aspectRatio(9 / 16, contentMode: .fit)
        .clipShape(.rect(cornerRadius: FiveQRadius.medium))
        .overlay {
            RoundedRectangle(cornerRadius: FiveQRadius.medium)
                .stroke(chapter.theme == .light ? FiveQColor.divider : .clear, lineWidth: 1)
        }
        .frame(maxHeight: 280)
    }

    private var background: Color {
        switch chapter.theme {
        case .light: FiveQColor.canvas
        case .dark: Color(red: 0.047, green: 0.094, blue: 0.125)
        case .accent: chapter.transitionAccentColor.swiftUIColor
        }
    }

    private var foreground: Color {
        switch chapter.theme {
        case .light: FiveQColor.ink
        case .dark: .white
        case .accent:
            chapter.transitionAccentColor.usesDarkForeground ? .black : .white
        }
    }
}

private extension TransitionAccentColor {
    var swiftUIColor: Color {
        Color(
            .sRGB,
            red: redComponent,
            green: greenComponent,
            blue: blueComponent,
            opacity: 1
        )
    }
}

@MainActor
private struct CreatorPreviewView: View {
    let recipe: EditRecipe
    let builder: MediaCompositionBuilder
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Group {
                if let player {
                    VideoPlayer(player: player)
                        .onAppear { player.play() }
                } else if let message {
                    FiveQEmptyStateView(
                        title: "Preview Unavailable",
                        message: message,
                        systemImage: "exclamationmark.triangle"
                    )
                } else {
                    FiveQLoadingView(message: "Preparing preview…")
                }
            }
            .background(FiveQColor.canvas)
            .navigationTitle("Preview")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
            .task {
                do {
                    let built = try await builder.build(recipe: recipe)
                    let item = AVPlayerItem(asset: built.composition)
                    item.videoComposition = built.videoComposition
                    item.audioMix = built.audioMix
                    player = AVPlayer(playerItem: item)
                } catch {
                    message = (error as? LocalizedError)?.errorDescription ?? "The composition could not be built."
                }
            }
            .onDisappear { player?.pause() }
        }
    }
}

private extension PublishJobStage {
    var displayName: String {
        switch self {
        case .draft: "Preparing"
        case .exporting: "Rendering Video"
        case .readyToUpload: "Ready to Upload"
        case .uploading: "Uploading"
        case .validating: "Finishing Up"
        case .succeeded: "Published"
        case .failed: "Needs Attention"
        case .canceled: "Canceled"
        }
    }
}

private struct TransferMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString).\(received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension)")
            try FileManager.default.copyItem(at: received.file, to: destination)
            return Self(url: destination)
        }
    }
}

private struct CameraRecordingPrompt: Identifiable, Equatable {
    let id: UUID
    let questionText: String
    let askerHandle: String
    let position: Int
    let total: Int
}

private struct RecordingQuestionPromptView: View {
    let prompt: CameraRecordingPrompt
    let isRecording: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: FiveQSpacing.small) {
            HStack {
                Text("Question \(prompt.position) of \(prompt.total)")
                    .font(.caption.weight(.semibold))
                Spacer()
                if isRecording {
                    Label("Recording", systemImage: "record.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                }
            }
            Text(prompt.questionText)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            Text("@\(prompt.askerHandle)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(FiveQSpacing.medium)
        .background(.regularMaterial, in: .rect(cornerRadius: FiveQRadius.medium))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "Question \(prompt.position) of \(prompt.total). \(prompt.questionText), from \(prompt.askerHandle)"
        )
    }
}

#Preview("Answer Recording Prompt") {
    ZStack(alignment: .top) {
        Color.black.ignoresSafeArea()
        RecordingQuestionPromptView(
            prompt: CameraRecordingPrompt(
                id: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
                questionText: "What is one thing you changed your mind about this year?",
                askerHandle: "maria",
                position: 2,
                total: 4
            ),
            isRecording: true
        )
        .padding()
    }
}

@MainActor
private struct CameraRecorderView: View {
    let service: CameraCaptureService
    let prompt: CameraRecordingPrompt
    let notice: String?
    let completion: @MainActor (URL?) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var preview: CameraPreviewSource?
    @State private var isRecording = false
    @State private var cameraMessage: String?
    @State private var isPreparing = true
    @State private var isProcessing = false
    @State private var processingMessage = "Saving…"
    @State private var sessionOwnerID = UUID()

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let preview {
                    CapturePreview(session: preview.session).ignoresSafeArea()
                } else if let cameraMessage {
                    ContentUnavailableView(
                        "Camera Unavailable",
                        systemImage: "video.slash",
                        description: Text(cameraMessage)
                    )
                    .foregroundStyle(.white)
                } else if isPreparing {
                    ProgressView("Preparing camera…").tint(.white)
                }
            }
            .overlay(alignment: .top) {
                VStack(spacing: FiveQSpacing.small) {
                    RecordingQuestionPromptView(
                        prompt: prompt,
                        isRecording: isRecording
                    )
                    if preview != nil, let message = notice ?? cameraMessage {
                        FiveQInlineNotice(
                            message: message,
                            systemImage: "exclamationmark.triangle.fill",
                            tint: .orange
                        )
                    }
                }
                .padding(.horizontal, FiveQSpacing.medium)
                .safeAreaPadding(.top, FiveQSpacing.small)
            }
            .safeAreaInset(edge: .bottom) {
                recorderControls
            }
            .task { await prepareCamera() }
            .onDisappear {
                let ownerID = sessionOwnerID
                Task { await service.stopSession(ownerID: ownerID) }
            }
        }
        .interactiveDismissDisabled()
    }

    private var recorderControls: some View {
        HStack {
            Button {
                Task { await cancel() }
            } label: {
                Label("Cancel", systemImage: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, FiveQSpacing.medium)
                    .frame(minHeight: 48)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .disabled(isProcessing)

            Spacer()

            if isProcessing {
                ProgressView(processingMessage)
                    .tint(.white)
                    .foregroundStyle(.white)
                    .padding(.horizontal, FiveQSpacing.medium)
                    .frame(minHeight: 48)
                    .background(.ultraThinMaterial, in: Capsule())
            } else {
                Button {
                    Task { await toggleRecording() }
                } label: {
                    ZStack {
                        Circle()
                            .fill(.white.opacity(0.95))
                            .frame(width: 72, height: 72)

                        if isRecording {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(.red)
                                .frame(width: 28, height: 28)
                        } else {
                            Circle()
                                .fill(.red)
                                .frame(width: 58, height: 58)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(preview == nil)
                .opacity(preview == nil ? 0.45 : 1)
                .accessibilityLabel(isRecording ? "Stop recording" : "Record")
            }
        }
        .padding(.horizontal, FiveQSpacing.large)
        .padding(.vertical, FiveQSpacing.small)
    }

    private func prepareCamera() async {
        do {
            let prepared = try await service.prepare(position: .front)
            try Task.checkCancellation()
            preview = prepared
            await service.startSession(ownerID: sessionOwnerID)
            try Task.checkCancellation()
        } catch is CancellationError {
            await service.stopSession(ownerID: sessionOwnerID)
            return
        } catch {
            cameraMessage = "Camera and microphone access are required to record an answer."
        }
        isPreparing = false
    }

    private func cancel() async {
        guard !isProcessing else { return }
        processingMessage = "Canceling…"
        isProcessing = true
        defer { isProcessing = false }
        await service.cancelRecording()
        isRecording = false
        let shouldDismiss = await completion(nil)
        await finishIfNeeded(shouldDismiss)
    }

    private func toggleRecording() async {
        guard !isProcessing else { return }
        processingMessage = isRecording ? "Saving…" : "Starting…"
        isProcessing = true
        defer { isProcessing = false }
        do {
            if isRecording {
                let url = try await service.stopRecording()
                isRecording = false
                let shouldDismiss = await completion(url)
                await finishIfNeeded(shouldDismiss)
            } else {
                let destination = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(UUID().uuidString).mov")
                try await service.startRecording(to: destination)
                cameraMessage = nil
                isRecording = true
            }
        } catch {
            isRecording = false
            cameraMessage = "Recording could not be completed."
        }
    }

    private func finishIfNeeded(_ shouldDismiss: Bool) async {
        guard shouldDismiss else { return }
        await service.stopSession(ownerID: sessionOwnerID)
        dismiss()
    }
}

private struct CapturePreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.previewLayer.session = session
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            previewLayer.videoGravity = .resizeAspectFill
        }

        required init?(coder: NSCoder) { nil }
    }
}
