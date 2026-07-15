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
    var recipe: EditRecipe
    var availableQuestions: [Question] = []
    var selectedQuestionIDs: Set<UUID> = []
    var isLoading = false
    var message: String?

    let publisher: PublishCoordinator
    let dependencies: AppDependencies
    private let requestedDraftID: UUID?

    init(draftID: UUID?, dependencies: AppDependencies) {
        requestedDraftID = draftID
        self.dependencies = dependencies
        recipe = EditRecipe(id: draftID ?? UUID())
        publisher = PublishCoordinator(dependencies: dependencies)
    }

    func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            if let requestedDraftID,
               let saved = try dependencies.persistence.recipe(id: requestedDraftID)
            {
                recipe = saved
            }
            var page = try await dependencies.repository.inbox(
                .received,
                cursor: nil,
                limit: 50
            )
            var received = page.items
            var seenCursors: Set<String> = []
            while let cursor = page.nextCursor, seenCursors.insert(cursor).inserted {
                page = try await dependencies.repository.inbox(
                    .received,
                    cursor: cursor,
                    limit: 50
                )
                received.append(contentsOf: page.items)
            }
            var knownIDs: Set<UUID> = []
            availableQuestions = received.filter {
                knownIDs.insert($0.id).inserted
                    && $0.state == .pending
                    && $0.reservedUntil.map { $0 <= .now } != false
            }
            await publisher.loadRecoveryJobs()
        } catch {
            message = "The creator could not load pending questions."
        }
    }

    func toggle(_ question: Question) {
        if selectedQuestionIDs.contains(question.id) {
            selectedQuestionIDs.remove(question.id)
        } else if selectedQuestionIDs.count < FiveQLimits.maximumQuestionsPerReel {
            selectedQuestionIDs.insert(question.id)
        }
    }

    func createChapters() {
        recipe.chapters = availableQuestions
            .filter { selectedQuestionIDs.contains($0.id) }
            .map {
                EditChapter(
                    questionID: $0.id,
                    questionText: $0.text,
                    asker: $0.asker
                )
            }
        touchAndSave()
    }

    func move(from offsets: IndexSet, to destination: Int) {
        recipe.chapters.move(fromOffsets: offsets, toOffset: destination)
        touchAndSave()
    }

    func updateChapter(id: UUID, _ update: (inout EditChapter) -> Void) {
        guard let index = recipe.chapters.firstIndex(where: { $0.id == id }) else { return }
        update(&recipe.chapters[index])
        touchAndSave()
    }

    func importVideo(from url: URL, chapterID: UUID) async throws {
        let isTemporary = url.standardizedFileURL.path.hasPrefix(
            FileManager.default.temporaryDirectory.standardizedFileURL.path
        )
        defer {
            if isTemporary { try? FileManager.default.removeItem(at: url) }
        }
        let imported = try await dependencies.videoImporter.importVideo(from: url)
        updateChapter(id: chapterID) { chapter in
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

    private func touchAndSave() {
        recipe.updatedAt = .now
        do { try dependencies.persistence.save(recipe: recipe) }
        catch { message = "The draft could not be saved." }
    }
}

@MainActor
struct CreatorView: View {
    let draftID: UUID?
    let dependencies: AppDependencies
    @State private var model: CreatorModel
    @State private var showingPreview = false

    init(draftID: UUID?, dependencies: AppDependencies) {
        self.draftID = draftID
        self.dependencies = dependencies
        _model = State(initialValue: CreatorModel(draftID: draftID, dependencies: dependencies))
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
        .navigationTitle("Create Video")
        .task { await model.load() }
        .sheet(isPresented: $showingPreview) {
            CreatorPreviewView(
                recipe: model.recipe,
                builder: dependencies.compositionBuilder
            )
        }
    }

    private var questionSelection: some View {
        List {
            Section {
                HStack(alignment: .top, spacing: FiveQSpacing.medium) {
                    VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
                        Text("Build Your Next Q&A")
                            .font(.headline)
                            .foregroundStyle(FiveQColor.ink)
                        Text("Choose up to five questions. Their order here becomes the chapter order.")
                            .font(.subheadline)
                            .foregroundStyle(FiveQColor.secondary)
                    }
                    Spacer(minLength: FiveQSpacing.small)
                    Text("\(model.selectedQuestionIDs.count) of \(FiveQLimits.maximumQuestionsPerReel)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(FiveQColor.action)
                }
                .padding(.vertical, FiveQSpacing.xSmall)
            }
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
            }
            if model.availableQuestions.isEmpty {
                FiveQEmptyStateView(
                    title: "No Questions Waiting",
                    message: "Questions from followers appear here.",
                    systemImage: "questionmark.bubble"
                )
                .listRowBackground(Color.clear)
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
        .safeAreaInset(edge: .bottom) {
            Button("Continue with \(model.selectedQuestionIDs.count)") {
                model.createChapters()
            }
            .frame(maxWidth: .infinity)
            .fiveQPrimaryAction()
            .disabled(model.selectedQuestionIDs.isEmpty)
            .padding(.horizontal, FiveQSpacing.medium)
            .padding(.vertical, FiveQSpacing.small)
            .frame(maxWidth: .infinity)
            .background(FiveQColor.surface)
            .overlay(alignment: .top) {
                Rectangle().fill(FiveQColor.divider).frame(height: 1)
            }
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
                                Label(
                                    chapter.clip == nil
                                        ? "Clip Needed"
                                        : "\(Double(chapter.totalDurationMilliseconds) / 1_000, format: .number.precision(.fractionLength(1))) seconds",
                                    systemImage: chapter.clip == nil ? "exclamationmark.circle" : "checkmark.circle.fill"
                                )
                                .font(.caption)
                                .foregroundStyle(chapter.clip == nil ? .orange : FiveQColor.secondary)
                            }
                        }
                        .padding(.vertical, FiveQSpacing.xSmall)
                    }
                    .fiveQListRow()
                }
                .onMove(perform: model.move)
            } header: {
                Text("Drag to Reorder")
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
                                Text(job.updatedAt, style: .relative)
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
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { EditButton() }
            ToolbarItemGroup(placement: .bottomBar) {
                Button("Preview", systemImage: "play.rectangle") { showingPreview = true }
                Spacer()
                Button("Publish", systemImage: "arrow.up.circle.fill") { model.publish() }
                    .buttonStyle(.borderedProminent)
                    .tint(FiveQColor.action)
                    .disabled(
                        !model.recipe.validationErrors().isEmpty
                            || model.publisher.activeJobID != nil
                    )
            }
        }
    }
}

@MainActor
private struct ChapterEditorView: View {
    let chapterID: UUID
    let model: CreatorModel
    @State private var photoItem: PhotosPickerItem?
    @State private var showingCamera = false
    @State private var isImporting = false
    @State private var importMessage: String?

    private var chapter: EditChapter? {
        model.recipe.chapters.first { $0.id == chapterID }
    }

    var body: some View {
        Form {
            if let chapter {
                Section("Question Card") {
                    TitleCardPreview(chapter: chapter)
                    Picker("Theme", selection: binding(\.theme, default: .dark)) {
                        ForEach(TitleCardTheme.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    Slider(
                        value: millisecondsBinding(\.titleCardDurationMilliseconds),
                        in: 2_500 ... 5_000,
                        step: 100
                    )
                    .accessibilityLabel("Title card duration")
                    .accessibilityValue(
                        "\(Double(chapter.titleCardDurationMilliseconds) / 1_000, format: .number.precision(.fractionLength(1))) seconds"
                    )
                    Text("Title \(Double(chapter.titleCardDurationMilliseconds) / 1_000, format: .number.precision(.fractionLength(1)))s")
                        .font(.caption)
                }

                Section("Answer Clip") {
                    PhotosPicker(selection: $photoItem, matching: .videos) {
                        Label(chapter.clip == nil ? "Import Video" : "Replace Video", systemImage: "photo.on.rectangle")
                    }
                    .disabled(isImporting)
                    if isImporting {
                        ProgressView("Downloading and importing video…")
                    }
                    if let importMessage {
                        Text(importMessage).font(.footnote).foregroundStyle(.red)
                    }
                    Button {
                        showingCamera = true
                    } label: {
                        Label("Record Video", systemImage: "video")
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

                Section("Transition") {
                    Picker("Style", selection: binding(\.transition, default: .cut)) {
                        ForEach(ChapterTransition.allCases, id: \.self) { Text(transitionLabel($0)).tag($0) }
                    }
                }

                Section("Timing") {
                    let remaining = FiveQLimits.maximumChapterDurationMilliseconds - chapter.totalDurationMilliseconds
                    Text("Chapter total: \(Double(chapter.totalDurationMilliseconds) / 1_000, format: .number.precision(.fractionLength(1)))s")
                    Text("Remaining: \(Double(remaining) / 1_000, format: .number.precision(.fractionLength(1)))s")
                        .foregroundStyle(remaining < 0 ? .red : .secondary)
                }
            }
        }
        .fiveQScreenBackground()
        .navigationTitle("Edit Chapter")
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
        .sheet(isPresented: $showingCamera) {
            CameraRecorderView(service: model.dependencies.camera) { url in
                showingCamera = false
                guard let url else { return }
                Task {
                    do { try await model.importVideo(from: url, chapterID: chapterID) }
                    catch { importMessage = "The recording could not be imported." }
                }
            }
        }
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

    private func transitionLabel(_ transition: ChapterTransition) -> String {
        switch transition {
        case .cut: "Cut"
        case .crossfade: "Crossfade"
        case .dipToBlack: "Dip to Black"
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
        case .accent: FiveQColor.action
        }
    }

    private var foreground: Color {
        chapter.theme == .light ? FiveQColor.ink : .white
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

@MainActor
private struct CameraRecorderView: View {
    let service: CameraCaptureService
    let completion: (URL?) -> Void
    @State private var preview: CameraPreviewSource?
    @State private var isRecording = false
    @State private var message: String?
    @State private var isPreparing = true

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let preview {
                    CapturePreview(session: preview.session).ignoresSafeArea()
                } else if let message {
                    ContentUnavailableView(
                        "Camera Unavailable",
                        systemImage: "video.slash",
                        description: Text(message)
                    )
                } else if isPreparing {
                    ProgressView("Preparing camera…").tint(.white)
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button("Cancel") {
                        Task {
                            await service.cancelRecording()
                            isRecording = false
                            completion(nil)
                        }
                    }
                    Spacer()
                    Button(isRecording ? "Stop" : "Record") {
                        Task { await toggleRecording() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(preview == nil)
                }
                .padding()
                .background(.bar)
            }
            .task {
                do {
                    preview = try await service.prepare(position: .front)
                    await service.startSession()
                } catch {
                    message = "Camera and microphone access are required to record an answer."
                }
                isPreparing = false
            }
            .onDisappear { Task { await service.stopSession() } }
        }
    }

    private func toggleRecording() async {
        do {
            if isRecording {
                let url = try await service.stopRecording()
                isRecording = false
                completion(url)
            } else {
                let destination = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(UUID().uuidString).mov")
                try await service.startRecording(to: destination)
                isRecording = true
            }
        } catch {
            isRecording = false
            message = "Recording could not be completed."
        }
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
