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
    private(set) var hasLoadedQuestions = false
    private(set) var loadError: String?
    private(set) var decliningQuestionIDs: Set<UUID> = []

    var canCreateChapters: Bool {
        !isLoading && !selectedQuestionIDs.isEmpty
            && selectedQuestionIDs.count <= FiveQLimits.maximumQuestionsPerReel
            && selectedQuestionIDs.isDisjoint(with: decliningQuestionIDs)
            && selectedQuestionIDs.isSubset(of: availableQuestions.map(\.id))
    }

    var firstChapterNeedingRecordingID: UUID? {
        recipe.chapters.first { $0.clip == nil }?.id
    }

    let publisher: PublishCoordinator
    let dependencies: AppDependencies
    private let requestedDraftID: UUID?
    private let highlightedQuestionID: UUID?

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
        guard !isLoading, decliningQuestionIDs.isEmpty else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            message = nil
            if !hasLoadedQuestions, recipe.chapters.isEmpty,
               let requestedDraftID,
               let saved = try dependencies.persistence.recipe(id: requestedDraftID)
            {
                recipe = saved
            }
            // A draft may still be uploading even when questions are offline.
            publisher.displayJob(for: recipe.id)
            loadSavedDrafts()
            var page = try await dependencies.repository.answerableQuestions(
                cursor: nil,
                limit: 50
            )
            var answerable = page.items
            var seenCursors: Set<String> = []
            while let cursor = page.nextCursor, seenCursors.insert(cursor).inserted {
                try Task.checkCancellation()
                page = try await dependencies.repository.answerableQuestions(
                    cursor: cursor,
                    limit: 50
                )
                answerable.append(contentsOf: page.items)
            }
            try Task.checkCancellation()
            var knownIDs: Set<UUID> = []
            availableQuestions = answerable.filter {
                knownIDs.insert($0.id).inserted
                    && $0.state == .pending
                    && $0.reservedUntil.map { $0 <= .now } != false
            }
            selectedQuestionIDs.formIntersection(Set(availableQuestions.map(\.id)))
            if !hasLoadedQuestions, let highlightedQuestionID {
                if availableQuestions.contains(where: { $0.id == highlightedQuestionID }) {
                    selectedQuestionIDs.insert(highlightedQuestionID)
                } else {
                    message = Self.unavailableQuestionMessage
                }
            }
            hasLoadedQuestions = true
            loadError = nil
            try dependencies.persistence.adoptLegacyDrafts(answerableQuestionIDs: Set(availableQuestions.map(\.id)))
            loadSavedDrafts()
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { loadError = "Questions couldn’t be loaded. Please try again." }
        }
    }

    func closeEditor() {
        guard !publisher.isPreparing else { return }
        recipe = EditRecipe()
        selectedQuestionIDs.removeAll()
        publisher.displayJob(for: recipe.id)
        message = nil
        loadSavedDrafts()
    }

    func refresh() async {
        await load()
    }

    func toggle(_ question: Question) {
        guard !decliningQuestionIDs.contains(question.id) else { return }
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
        guard !isLoading, decliningQuestionIDs.insert(question.id).inserted else { return }
        defer { decliningQuestionIDs.remove(question.id) }
        do {
            let result = try await dependencies.repository.decline(id: question.id)
            guard result.id == question.id, result.state == .declined else {
                message = "The question could not be declined."
                return
            }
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
        } catch LocalPersistenceController.AccessError.publishing {
            message = "This draft is publishing. Open it and cancel the upload before deleting it."
        } catch {
            message = "The draft could not be deleted."
        }
    }

    @discardableResult
    func createChapters() -> Bool {
        guard canCreateChapters else { return false }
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
        guard !publisher.isLocked else { return }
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
        guard !publisher.isLocked,
              let index = recipe.chapters.firstIndex(where: { $0.id == id }) else { return false }
        let previousRecipe = recipe
        update(&recipe.chapters[index])
        guard touchAndSave() else {
            recipe = previousRecipe
            return false
        }
        return true
    }

    @discardableResult
    func saveEdits(_ chapters: [EditChapter]) -> Bool {
        guard !publisher.isLocked, chapters.count == recipe.chapters.count,
              Set(chapters.map(\.id)) == Set(recipe.chapters.map(\.id)) else { return false }
        let previousRecipe = recipe
        recipe.chapters = chapters
        guard touchAndSave() else {
            recipe = previousRecipe
            return false
        }
        message = nil
        return true
    }

    func applyMusicToAll(_ selection: MusicSelection?) {
        var chapters = recipe.chapters
        for index in chapters.indices { chapters[index].music = selection }
        saveEdits(chapters)
    }

    func importVideo(from url: URL, chapterID: UUID) async throws {
        let isTemporary = url.standardizedFileURL.path.hasPrefix(
            FileManager.default.temporaryDirectory.standardizedFileURL.path
        )
        defer {
            if isTemporary { try? FileManager.default.removeItem(at: url) }
        }
        let imported = try await dependencies.videoImporter.importVideo(from: url)
        let current = recipe
        let saved = updateChapter(id: chapterID) { chapter in
            let allowed = current.recordingLimit(for: chapter)
            chapter.clip = ClipEdit(
                source: imported.reference,
                trimEndMilliseconds: min(imported.durationMilliseconds, allowed),
                sourceDurationMilliseconds: imported.durationMilliseconds,
                fitToFrame: imported.isLandscape ? true : nil,
                backgroundColor: chapter.clip?.backgroundColor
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
            message = "Each question needs an answer clip. Keep the title, clip and transition within 60 seconds."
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

struct AnswerQuestionLabel: View {
    let asker: ProfileSummary
    let text: String
    let isSelected: Bool
    var isDeclining = false

    var body: some View {
        HStack(alignment: .top, spacing: FiveQSpacing.medium) {
            FiveQAvatar(
                imageURL: asker.avatarURL,
                name: asker.displayName,
                size: 38,
                placeholderColor: FiveQColor.ink
            )
            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                Text(text)
                    .font(.body.weight(.medium))
                    .foregroundStyle(FiveQColor.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text("@\(asker.handle)")
                    .font(.caption)
                    .foregroundStyle(FiveQColor.ink)
            }
            Spacer()
            if isDeclining {
                ProgressView().accessibilityLabel("Declining question")
            } else {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(FiveQColor.ink)
            }
        }
    }
}

@MainActor
struct CreatorView: View {
    let draftID: UUID?
    let highlightedQuestionID: UUID?
    let viewer: ProfileSummary?
    let dependencies: AppDependencies
    @State private var model: CreatorModel
    @State private var previewPlayback: EditorPlayback?
    @State private var recordingPresentation: AnswerRecordingPresentation?
    @Environment(\.dismiss) private var dismiss

    init(
        draftID: UUID?,
        highlightedQuestionID: UUID? = nil,
        viewer: ProfileSummary? = nil,
        dependencies: AppDependencies
    ) {
        self.draftID = draftID
        self.highlightedQuestionID = highlightedQuestionID
        self.viewer = viewer
        self.dependencies = dependencies
        _model = State(initialValue: CreatorModel(
            draftID: draftID,
            highlightedQuestionID: highlightedQuestionID,
            dependencies: dependencies
        ))
    }

    var body: some View {
        Group {
            if !model.hasLoadedQuestions && model.loadError == nil && model.recipe.chapters.isEmpty {
                FiveQDelayedProgress("Loading questions")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.recipe.chapters.isEmpty {
                questionSelection
            } else {
                VideoEditorView(
                    model: model,
                    close: closeVideo,
                    preview: { previewPlayback = $0 },
                    continueRecording: startRecordingMissingAnswers
                )
            }
        }
        .background(FiveQColor.canvas)
        .navigationTitle(model.recipe.chapters.isEmpty ? "Answer" : "Edit Video")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.recipe.chapters.isEmpty {
                ToolbarItem(placement: .principal) {
                    FiveQBrandMark(size: 22).accessibilityLabel("5Q")
                }
            }
        }
        .task { await model.load() }
        .fullScreenCover(item: $previewPlayback) { playback in
            CreatorPreviewView(
                recipe: model.recipe,
                builder: dependencies.compositionBuilder,
                playback: playback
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
        Group {
            if model.availableQuestions.isEmpty && model.savedDrafts.isEmpty && model.loadError == nil {
                DiscoveryEmptyView(
                    title: "No Questions Waiting",
                    message: "Share your profile so friends can send you questions."
                ) {
                    if let viewer {
                        VStack(spacing: 12) {
                            FiveQAvatar(imageURL: viewer.avatarURL, name: viewer.displayName, size: 104)
                            Text("@\(viewer.handle)")
                                .font(.headline)
                                .foregroundStyle(FiveQColor.ink)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }
                } action: {
                    if let id = viewer?.id,
                       let url = URL(string: "https://\(FiveQRoute.universalLinkHost)/profiles/\(id.uuidString.lowercased())") {
                        ShareLink(item: url) {
                            Label("Share Profile", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                        .accessibilityIdentifier("answer.shareProfile")
                    }
                }
            } else {
                questionList
            }
        }
        .refreshable { await model.refresh() }
        .safeAreaInset(edge: .bottom) {
            if model.message != nil || !model.availableQuestions.isEmpty {
                recordingActions
            }
        }
    }

    private var questionList: some View {
        List {
            if let error = model.loadError {
                Section {
                    FiveQInlineNotice(
                        message: error,
                        systemImage: "wifi.exclamationmark",
                        tint: FiveQColor.secondary
                    )
                    Button("Try Again") { Task { await model.refresh() } }
                        .disabled(model.isLoading)
                }
                .listRowBackground(Color.clear)
            }
            if !model.savedDrafts.isEmpty {
                Section {
                    ForEach(model.savedDrafts) { draft in
                        NavigationLink(value: FiveQRoute.creator(draft.id)) {
                            SavedDraftRow(draft: draft)
                        }
                        .accessibilityIdentifier("answer.draft.\(draft.id.uuidString)")
                        .fiveQListRow()
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button("Delete", role: .destructive) {
                                model.deleteDraft(draft)
                            }
                            .accessibilityLabel("Delete draft")
                        }
                    }
                } header: {
                    FiveQSectionHeader("Saved Drafts")
                }
            }
            if !model.availableQuestions.isEmpty {
                questions
            }
        }
        .fiveQScreenBackground()
    }

    private var questions: some View {
        Section {
            HStack(alignment: .firstTextBaseline, spacing: FiveQSpacing.medium) {
                Text("Build Your Next Video")
                    .font(.system(.headline, design: .rounded, weight: .bold))
                    .foregroundStyle(FiveQColor.ink)
                Spacer(minLength: FiveQSpacing.small)
                Text("\(model.selectedQuestionIDs.count) of \(FiveQLimits.maximumQuestionsPerReel)")
                    .font(.caption.weight(.semibold))
                    .fixedSize()
                    .foregroundStyle(FiveQColor.ink)
            }
            .padding(.vertical, FiveQSpacing.xSmall)
            .fiveQListRow()
            ForEach(model.availableQuestions) { question in
                let isSelected = model.selectedQuestionIDs.contains(question.id)
                let isDeclining = model.decliningQuestionIDs.contains(question.id)
                Button {
                    model.toggle(question)
                } label: {
                    AnswerQuestionLabel(
                        asker: question.asker,
                        text: question.text,
                        isSelected: isSelected,
                        isDeclining: isDeclining
                    )
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(isDeclining)
                .fiveQListRow()
                .accessibilityValue(isSelected ? "Selected" : "Not selected")
                .accessibilityIdentifier("answer.question.\(question.id.uuidString)")
                .accessibilityHint("Double tap to \(isSelected ? "remove" : "add") this question.")
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button("Decline", role: .destructive) {
                        Task { await model.decline(question) }
                    }
                    .disabled(model.isLoading || isDeclining)
                    .accessibilityLabel("Decline question from \(question.asker.displayName)")
                }
            }
        }
    }

    private var recordingActions: some View {
        VStack(spacing: FiveQSpacing.small) {
            if let message = model.message {
                FiveQInlineNotice(
                    message: message,
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .orange
                )
                .background(FiveQColor.canvas, in: .rect(cornerRadius: FiveQRadius.medium))
            }
            if !model.availableQuestions.isEmpty {
                Button {
                    if model.createChapters() {
                        startRecordingMissingAnswers()
                    }
                } label: {
                    Text("Record Answer")
                        .frame(maxWidth: .infinity)
                }
                .fiveQPrimaryAction()
                .disabled(!model.canCreateChapters)
                .accessibilityIdentifier("answer.record")
            }
        }
        .padding(.horizontal, FiveQSpacing.medium)
        .padding(.top, FiveQSpacing.small)
        .padding(.bottom, FiveQSpacing.medium)
        .background(FiveQColor.canvas.ignoresSafeArea(edges: .bottom))
    }

    private func closeVideo() {
        guard !model.publisher.isPreparing else { return }
        if draftID != nil || highlightedQuestionID != nil {
            dismiss()
        } else {
            model.closeEditor()
            Task { await model.refresh() }
        }
    }

    private func startRecordingMissingAnswers() {
        guard let startingChapterID = model.firstChapterNeedingRecordingID else { return }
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
                        total: model.recipe.chapters.count,
                        limitMilliseconds: model.recipe.recordingLimit(for: chapter)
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
                        importMessage = (error as? VideoImportError)?.errorDescription
                            ?? "The response couldn’t be saved. Please try again."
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
private struct CreatorPreviewView: View {
    let recipe: EditRecipe
    let builder: MediaCompositionBuilder
    let playback: EditorPlayback
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var player: AVPlayer?
    @State private var shouldResume = true
    @State private var message: String?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            Group {
                if let player {
                    FullScreenVideo(player: player)
                        .ignoresSafeArea()
                        .onAppear { playPreview() }
                        .onChange(of: player.isMuted) { _, _ in
                            playback.syncPreviewMute(from: player, active: scenePhase == .active)
                        }
                } else if let message {
                    FiveQEmptyStateView(
                        title: "Preview Unavailable",
                        message: message,
                        systemImage: "exclamationmark.triangle"
                    )
                    .background(FiveQColor.canvas)
                } else {
                    ProgressView("Preparing preview…")
                        .tint(.white)
                        .foregroundStyle(.white)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task {
                do {
                    let built = try await builder.build(recipe: recipe)
                    try Task.checkCancellation()
                    let item = AVPlayerItem(asset: built.composition)
                    item.videoComposition = built.videoComposition
                    item.audioMix = built.audioMix
                    player = playback.fullScreenPlayer(for: item)
                } catch {
                    message = (error as? LocalizedError)?.errorDescription ?? "The composition could not be built."
                }
            }
            .onChange(of: scenePhase) { oldPhase, phase in
                if phase == .active {
                    playPreview()
                } else if oldPhase == .active, let player {
                    shouldResume = player.rate > 0
                    player.pause()
                    PlaybackAudioSession.end()
                }
            }
            .onDisappear {
                shouldResume = false
                player?.pause()
                player = nil
                PlaybackAudioSession.end()
            }

            Button("Close", systemImage: "xmark") { dismiss() }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .controlSize(.large)
                .accessibilityIdentifier("preview.close")
                .padding(FiveQSpacing.medium)
        }
        .statusBarHidden()
    }

    private func playPreview() {
        guard shouldResume, scenePhase == .active, let player else { return }
        do {
            try PlaybackAudioSession.prepare(muted: player.isMuted)
            player.play()
        } catch {
            self.player = nil
            message = "Audio is unavailable. Check your output device and reopen the preview."
        }
    }
}

extension PublishJobStage {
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

struct TransferMovie: Transferable {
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

extension EditRecipe {
    func chapterLimit(for chapter: EditChapter) -> Int {
        let otherTime = renderedDurationMilliseconds - chapter.totalDurationMilliseconds
        return min(FiveQLimits.maximumChapterDurationMilliseconds,
                   FiveQLimits.maximumReelDurationMilliseconds - otherTime)
    }

    func recordingLimit(for chapter: EditChapter) -> Int {
        chapterLimit(for: chapter) - chapter.titleCardDurationMilliseconds - chapter.transitionDurationMilliseconds
    }
}

struct CameraRecordingPrompt: Identifiable, Equatable {
    let id: UUID
    let questionText: String
    let askerHandle: String
    let position: Int
    let total: Int
    let limitMilliseconds: Int
}

private struct RecordingQuestionPromptView: View {
    let prompt: CameraRecordingPrompt
    let isRecording: Bool
    var elapsedMilliseconds: Int = 0

    private var secondsLeft: Int {
        max(0, prompt.limitMilliseconds - elapsedMilliseconds + 999) / 1_000
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FiveQSpacing.small) {
            HStack {
                Text("Question \(prompt.position) of \(prompt.total)")
                    .font(.caption.weight(.semibold))
                Spacer()
                if isRecording {
                    Label("Recording · \(secondsLeft)s left", systemImage: "record.circle.fill")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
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
        .accessibilityValue(isRecording ? "Recording, \(secondsLeft) seconds left" : "")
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
                total: 4,
                limitMilliseconds: 57_000
            ),
            isRecording: true
        )
        .padding()
    }
}

@MainActor
struct CameraRecorderView: View {
    let service: CameraCaptureService
    let prompt: CameraRecordingPrompt
    let notice: String?
    let completion: @MainActor (URL?) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var photoItem: PhotosPickerItem?
    @State private var needsPermission = false
    @State private var importMessage: String?
    @State private var preview: CameraPreviewSource?
    @State private var isRecording = false
    @State private var elapsedMilliseconds = 0
    @State private var cameraMessage: String?
    @State private var isPreparing = true
    @State private var isProcessing = false
    @State private var isFlipping = false
    @State private var feedbackCount = 0
    @State private var processingMessage = "Saving…"
    @State private var sessionOwnerID = UUID()

    var body: some View {
        NavigationStack {
            ZStack {
                (preview == nil ? FiveQColor.canvas : Color.black).ignoresSafeArea()
                if let preview {
                    CapturePreview(source: preview).ignoresSafeArea()
                } else if let cameraMessage {
                    ContentUnavailableView {
                        Label("Recording Unavailable", systemImage: "video.slash")
                    } description: {
                        Text(importMessage ?? notice ?? cameraMessage)
                    } actions: {
                        PhotosPicker(selection: $photoItem, matching: .videos) {
                            Label("Import Answer", systemImage: "photo.on.rectangle")
                        }
                        .foregroundStyle(FiveQColor.onAction)
                        .buttonStyle(.borderedProminent)
                        .tint(FiveQColor.action)
                        .accessibilityIdentifier("creator.import")
                        if needsPermission, let url = URL(string: UIApplication.openSettingsURLString) {
                            Button("Open Settings") { openURL(url) }
                                .buttonStyle(.bordered)
                        }
                    }
                    .disabled(isProcessing)
                } else if isPreparing {
                    ProgressView("Preparing camera…").tint(FiveQColor.action)
                }
            }
            .safeAreaInset(edge: .top) {
                VStack(spacing: FiveQSpacing.small) {
                    RecordingQuestionPromptView(
                        prompt: prompt,
                        isRecording: isRecording,
                        elapsedMilliseconds: elapsedMilliseconds
                    )
                    if preview != nil, let message = notice ?? cameraMessage {
                        FiveQInlineNotice(
                            message: message,
                            systemImage: "exclamationmark.triangle.fill",
                            tint: FiveQColor.danger
                        )
                        .background(FiveQColor.surface, in: .rect(cornerRadius: FiveQRadius.medium))
                    }
                }
                .padding(.horizontal, FiveQSpacing.medium)
                .safeAreaPadding(.top, FiveQSpacing.small)
            }
            .safeAreaInset(edge: .bottom) {
                recorderControls
            }
            .sensoryFeedback(.impact(weight: .medium), trigger: feedbackCount)
            .task { await prepareCamera() }
            .task(id: isRecording) {
                while isRecording, !Task.isCancelled {
                    guard let elapsed = await service.recordingMilliseconds() else {
                        guard !Task.isCancelled, isRecording, !isProcessing else { return }
                        Task {
                            if isRecording { await toggleRecording() }
                        }
                        return
                    }
                    elapsedMilliseconds = elapsed
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active, needsPermission, !isPreparing, !isProcessing {
                    Task { await prepareCamera() }
                }
            }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                Task { await importAnswer(item) }
            }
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
                Label("Back", systemImage: "chevron.backward")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, FiveQSpacing.medium)
                    .frame(minHeight: 48)
                    .background(.regularMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(FiveQColor.ink)
            .disabled(isProcessing || isFlipping)
            .accessibilityIdentifier("creator.cancelCapture")
            .frame(maxWidth: .infinity, alignment: .leading)

            if isProcessing {
                ProgressView()
                    .controlSize(.small)
                    .tint(FiveQColor.ink)
                    .frame(width: 48, height: 48)
                    .background(.regularMaterial, in: Circle())
                    .frame(width: 72, height: 72)
                    .accessibilityLabel(processingMessage)
            } else if preview != nil {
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
                .disabled(isFlipping)
                .accessibilityLabel(isRecording ? "Stop recording" : "Record")
                .accessibilityIdentifier("creator.capture")
            }

            if let preview {
                Button {
                    Task { await flipCamera() }
                } label: {
                    Image(systemName: "camera.rotate.fill")
                        .font(.title3)
                        .foregroundStyle(FiveQColor.ink)
                        .frame(width: 48, height: 48)
                        .background(.regularMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("creator.flipCamera")
                .accessibilityLabel("Flip camera")
                .accessibilityValue(preview.device.position == .front ? "Front camera" : "Back camera")
                .disabled(!preview.canFlip || isRecording || isProcessing || isFlipping)
                .opacity(preview.canFlip ? 1 : 0)
                .accessibilityHidden(!preview.canFlip)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, FiveQSpacing.large)
        .padding(.vertical, FiveQSpacing.small)
    }

    private func flipCamera() async {
        guard !isRecording, !isProcessing, !isFlipping, preview?.canFlip == true else { return }
        isFlipping = true
        defer { isFlipping = false }
        do {
            preview = try await service.flipCamera(ownerID: sessionOwnerID)
            cameraMessage = nil
        } catch {
            cameraMessage = "Couldn’t switch cameras. Try again."
        }
    }

    private func prepareCamera() async {
        isPreparing = true
        cameraMessage = nil
        needsPermission = false
        defer { isPreparing = false }
        do {
            let prepared = try await service.prepare(position: .front)
            try Task.checkCancellation()
            await service.startSession(ownerID: sessionOwnerID)
            try Task.checkCancellation()
            guard prepared.session.isRunning else { throw CameraCaptureError.cameraUnavailable }
            preview = prepared
        } catch is CancellationError {
            await service.stopSession(ownerID: sessionOwnerID)
            return
        } catch {
            let failure = error as? CameraCaptureError
            needsPermission = failure == .cameraPermissionDenied || failure == .microphonePermissionDenied
            cameraMessage = failure?.errorDescription ?? "The camera couldn’t start. Please try again."
        }
    }

    private func importAnswer(_ item: PhotosPickerItem) async {
        guard !isProcessing else { return }
        processingMessage = "Importing…"
        isProcessing = true
        importMessage = nil
        defer {
            isProcessing = false
            photoItem = nil
        }
        do {
            guard let movie = try await item.loadTransferable(type: TransferMovie.self) else {
                importMessage = "This video isn’t available. Choose another clip."
                return
            }
            let shouldDismiss = await completion(movie.url)
            await finishIfNeeded(shouldDismiss)
        } catch {
            importMessage = "The selected video couldn’t be imported."
        }
    }

    private func cancel() async {
        guard !isProcessing, !isFlipping else { return }
        processingMessage = "Going back…"
        isProcessing = true
        defer { isProcessing = false }
        await service.cancelRecording()
        isRecording = false
        let shouldDismiss = await completion(nil)
        await finishIfNeeded(shouldDismiss)
    }

    private func toggleRecording() async {
        guard !isProcessing, !isFlipping else { return }
        processingMessage = isRecording ? "Saving…" : "Starting…"
        isProcessing = true
        defer { isProcessing = false }
        do {
            if isRecording {
                let url = try await service.stopRecording()
                isRecording = false
                await playFeedback(.end)
                let shouldDismiss = await completion(url)
                await finishIfNeeded(shouldDismiss)
            } else {
                let destination = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(UUID().uuidString).mov")
                try await service.startRecording(to: destination, limitMilliseconds: prompt.limitMilliseconds) {
                    await playFeedback(.start)
                }
                elapsedMilliseconds = 0
                cameraMessage = nil
                isRecording = true
            }
        } catch {
            isRecording = false
            cameraMessage = (error as? CameraCaptureError)?.errorDescription
                ?? "Recording couldn’t be completed. Please try again."
        }
    }

    private func playFeedback(_ cue: RecordingCue) async {
        feedbackCount += 1
        guard let url = cue.url, let player = try? AVAudioPlayer(contentsOf: url), player.play() else { return }
        // Keep the file paused (or the session alive at the end) until the
        // sound clears the output route. Never switch to a playback category.
        let latency = AVAudioSession.sharedInstance().outputLatency
        try? await Task.sleep(for: .seconds(player.duration + latency + 0.03))
        player.stop()
    }

    private func finishIfNeeded(_ shouldDismiss: Bool) async {
        guard shouldDismiss else { return }
        await service.stopSession(ownerID: sessionOwnerID)
        dismiss()
    }
}

enum RecordingCue: String {
    case start = "RecordStart"
    case end = "RecordEnd"

    var url: URL? {
        Bundle.main.url(forResource: rawValue, withExtension: "wav")
            ?? Bundle.main.url(forResource: rawValue, withExtension: "wav", subdirectory: "Sounds")
    }
}

private struct CapturePreview: UIViewRepresentable {
    let source: CameraPreviewSource

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.connect(source)
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.connect(source)
    }

    final class PreviewView: UIView {
        private var source: CameraPreviewSource?
        private var rotation: AVCaptureDevice.RotationCoordinator?
        private var observation: NSKeyValueObservation?

        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            previewLayer.videoGravity = .resizeAspectFill
        }

        func connect(_ source: CameraPreviewSource) {
            guard self.source !== source else { return }
            self.source = source
            if previewLayer.session !== source.session { previewLayer.session = source.session }
            let coordinator = AVCaptureDevice.RotationCoordinator(device: source.device, previewLayer: previewLayer)
            rotation = coordinator
            observation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) {
                @Sendable [weak self] _, _ in
                Task { @MainActor [weak self] in self?.alignPreview() }
            }
        }

        private func alignPreview() {
            guard let connection = previewLayer.connection, let rotation else { return }
            let angle = rotation.videoRotationAngleForHorizonLevelPreview
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = source?.device.position == .front
            }
        }

        required init?(coder: NSCoder) { nil }
    }
}
