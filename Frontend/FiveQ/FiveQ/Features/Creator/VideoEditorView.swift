@preconcurrency import AVFoundation
import FiveQDesign
import FiveQDomain
import FiveQMedia
import PhotosUI
import SwiftUI

@MainActor
struct VideoEditorView: View {
    let model: CreatorModel
    let close: () -> Void
    let preview: () -> Void
    let continueRecording: () -> Void

    @State private var confirmPublish = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var playback = EditorPlayback()
    @State private var initialized = false
    @State private var tool: Tool?
    @State private var sampleTime: Int?
    @State private var request: Int?
    @State private var demo: Demo?
    @State private var muted = false
    @State private var showMusic = false
    @State private var showMix = false
    @State private var mixSnapshot: Snapshot?
    @State private var photoItem: PhotosPickerItem?
    @State private var cameraPrompt: CameraRecordingPrompt?
    @State private var importing = false
    @State private var importMessage: String?
    @State private var undoStack: [Snapshot] = []
    @State private var redoStack: [Snapshot] = []

    private enum Tool: Equatable {
        case card(CardTool), video(ClipTool)
    }

    private struct Demo {
        let end: Int
        let restore: Int
    }

    private struct Snapshot {
        let chapters: [EditChapter]
        let time: Int
    }

    // Keep an incomplete recording session editable without trying to compose absent video.
    private var recipe: EditRecipe {
        var current = model.recipe
        let recorded = current.chapters.filter { $0.clip != nil }
        current.chapters = recorded.isEmpty ? Array(current.chapters.prefix(1)) : recorded
        return current
    }

    private var timeline: [ChapterTimeline] { recipe.timeline() }
    private var duration: Int { timeline.last?.transitionRange.end ?? 0 }
    private var openingTime: Int {
        let row = timeline.first
        return (row?.answerRange.start ?? 0) + min(400, (row?.answerRange.duration ?? 0) / 2)
    }
    private var playhead: Int { initialized ? playback.time : openingTime }
    private var selectionTime: Int { demo?.restore ?? playhead }
    private var index: Int {
        timeline.lastIndex { $0.chapterStartMilliseconds <= selectionTime } ?? 0
    }
    private var chapter: EditChapter { recipe.chapters[index] }
    private var range: ChapterTimeline { timeline[index] }
    private var isCard: Bool { selectionTime < range.answerRange.start }
    private var isLast: Bool { recipe.chapters.last?.id == chapter.id }
    private var mediaRoot: URL { model.dependencies.persistence.mediaRoot }
    private var snapshot: Snapshot { Snapshot(chapters: model.recipe.chapters, time: selectionTime) }
    private var localTime: Int {
        min(max(0, playhead - range.answerRange.start), max(0, range.answerRange.duration - 1))
    }

    // A cover timestamp has no effect on the video itself. Defer level changes
    // while the audio sheet is open so its sliders do not rebuild the player.
    private var previewKey: [EditChapter] {
        if showMix { return [] }
        return recipe.chapters.map { source in
            var chapter = source
            chapter.coverFrameMilliseconds = 0
            return chapter
        }
    }

    var body: some View {
        editor
            .buttonStyle(.plain)
            .foregroundStyle(FiveQColor.ink)
            .fiveQScreenBackground()
            .toolbar(.hidden, for: .navigationBar, .tabBar)
            .task(id: previewKey) { if !showMix { await refreshPreview() } }
            .onChange(of: model.recipe.chapters.compactMap(\.clip).count) { _, _ in
                // A resumed recording can add multiple answers in one camera session.
                undoStack.removeAll()
                redoStack.removeAll()
                tool = nil
            }
            .onChange(of: playback.isPreparing) { _, preparing in
                guard !preparing else { return }
                sampleTime = nil
                if demo != nil, playback.message == nil, scenePhase == .active { playback.toggle() }
                else { demo = nil }
            }
            .onChange(of: playback.time) { _, time in
                if let demo, request == nil, time >= demo.end && !playback.isPreparing {
                    stopDemo()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { stopDemo(); playback.pause() }
            }
            .onDisappear {
                request = request ?? selectionTime
                demo = nil
                playback.stop()
            }
            .sheet(isPresented: $showMusic) {
                MusicLibraryView(selectedID: chapter.music?.trackID) { track in
                    chapterBinding.music.wrappedValue = track.selection(replacing: chapter.music)
                }
            }
            .sheet(isPresented: $showMix, onDismiss: {
                if let mixSnapshot, mixSnapshot.chapters != model.recipe.chapters { remember(mixSnapshot) }
                mixSnapshot = nil
            }) { mixPanel }
            .sheet(isPresented: $confirmPublish) {
                EditorConfirmation(
                    title: "Publish to 5Q?",
                    message: recipe.chapters.count == 1
                        ? "Your answer will appear on your profile."
                        : "Your \(recipe.chapters.count) answers will appear together in one video on your profile.",
                    action: "Publish Video"
                ) {
                    model.publish()
                }
            }
            .onChange(of: photoItem) { _, item in
                if let item { importMovie(item, into: chapter.id) }
            }
            .fullScreenCover(item: $cameraPrompt) { prompt in
                CameraRecorderView(service: model.dependencies.camera, prompt: prompt, notice: importMessage) { url in
                    guard let url else { return true }
                    return await replaceVideo(url, into: prompt.id)
                }
            }
    }

    @ViewBuilder private var editor: some View {
        if recipe.chapters.isEmpty {
            Button("Close", action: close)
        } else {
            VStack(spacing: 0) {
                header
                if chapter.clip == nil {
                    missingClip
                } else {
                    GeometryReader { proxy in
                        let wide = proxy.size.width >= 650 && proxy.size.width > proxy.size.height
                        if wide {
                            HStack(spacing: 0) {
                                stage.frame(width: proxy.size.width * 0.42)
                                inspector
                                    .padding(.horizontal, 12)
                                    .padding(.bottom, 6)
                            }
                        } else {
                            VStack(spacing: 0) {
                                stage
                                controls
                            }
                        }
                    }
                }
            }
            .disabled(importing)
            .overlay { if importing { ProgressView("Importing…").padding().background(.regularMaterial, in: .rect(cornerRadius: 16)) } }
            .overlay(alignment: .top) {
                if let message = importMessage ?? model.message {
                    Button { importMessage = nil; model.message = nil } label: {
                        Label(message, systemImage: "xmark.circle.fill")
                            .font(.footnote).padding().background(.ultraThickMaterial, in: .rect(cornerRadius: 16))
                    }
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            Button {
                playback.pause()
                close()
            } label: {
                Image(systemName: "xmark").font(.body.weight(.semibold))
                    .frame(width: 44, height: 44).contentShape(.rect)
            }
            .accessibilityIdentifier("creator.close")
            .accessibilityLabel("Close and save draft")
            .disabled(model.publisher.isPreparing)

            if timeline.count > 1 { answerMenu }
            Spacer()
            if model.firstChapterNeedingRecordingID != nil {
                if chapter.clip != nil {
                    Button("Continue") { resumeRecording() }
                        .accessibilityLabel("Continue Recording")
                        .editorPrimary()
                }
            } else {
                Button(model.publisher.stage == .succeeded ? "Published" : "Publish") {
                    stopDemo()
                    playback.pause()
                    confirmPublish = true
                }
                .editorPrimary()
                .accessibilityIdentifier("creator.publish")
                .disabled(model.publisher.isLocked || !model.recipe.validationErrors().isEmpty)
            }
        }
        .padding(.leading, 4)
        .padding(.trailing, 12)
        .frame(height: 52)
        .overlay {
            Text("Edit Video")
                .font(.headline)
                .lineLimit(1).minimumScaleFactor(0.75)
                .padding(.horizontal, 100)
                .allowsHitTesting(false)
        }
    }

    private var answerMenu: some View {
        Menu {
            Button("Move Back", systemImage: "arrow.left") { reorder(by: -1) }
                .disabled(index == 0 || model.publisher.isLocked)
            Button("Move Forward", systemImage: "arrow.right") { reorder(by: 1) }
                .disabled(isLast || model.publisher.isLocked)
        } label: {
            Image(systemName: "arrow.left.arrow.right")
                .font(.body.weight(.medium)).frame(width: 44, height: 44).contentShape(.rect)
        }
        .accessibilityIdentifier("creator.order")
        .accessibilityLabel("Reorder answer")
        .accessibilityValue("\(index + 1) of \(timeline.count)")
        .simultaneousGesture(TapGesture().onEnded { stopDemo(); playback.pause() })
    }

    private func reorder(by offset: Int) {
        stopDemo()
        playback.pause()
        let prior = snapshot
        let within = min(selectionTime - range.chapterStartMilliseconds, chapter.totalDurationMilliseconds - 1)
        let order = index + offset
        var items = model.recipe.chapters
        guard timeline.indices.contains(order),
              let current = items.firstIndex(where: { $0.id == chapter.id }),
              let destination = items.firstIndex(where: { $0.id == timeline[order].chapterID }) else { return }
        items.swapAt(current, destination)
        let newStart = EditRecipe(chapters: items.filter { $0.clip != nil }).timeline()[order].chapterStartMilliseconds
        request = newStart + within
        tool = nil
        save(items, before: prior)
    }

    private func resumeRecording() {
        stopDemo()
        playback.pause()
        continueRecording()
    }

    private func historyButton(undo: Bool) -> some View {
        let unavailable = undo ? undoStack.isEmpty : redoStack.isEmpty
        return Button {
            restore(undo: undo)
        } label: {
            Image(systemName: undo ? "arrow.uturn.backward" : "arrow.uturn.forward")
                .font(.body.weight(.medium))
                .foregroundStyle(FiveQColor.ink.opacity(unavailable ? 0.28 : 1))
                .frame(width: 44, height: 44).contentShape(.rect)
        }
        .accessibilityLabel(undo ? "Undo" : "Redo")
        .accessibilityIdentifier(undo ? "creator.editor.undo" : "creator.editor.redo")
        .disabled(unavailable || model.publisher.isLocked)
    }

    private var stage: some View {
        ZStack {
            Color.black
            EditorPlayerView(player: playback.player)
            if let sampleTime, let clip = chapter.clip {
                TrimFrame(clip: clip, mediaRoot: mediaRoot, time: sampleTime)
                    .id(clip.source)
            }
            if let message = playback.message {
                Text(message).font(.footnote).multilineTextAlignment(.center).foregroundStyle(.white)
                    .padding().background(.black.opacity(0.7), in: .rect(cornerRadius: 12))
            } else if playback.isPreparing && playback.player.currentItem == nil {
                ProgressView().tint(.white)
            }
        }
        .aspectRatio(9.0 / 16.0, contentMode: .fit)
        .clipShape(.rect(cornerRadius: 12))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        .onTapGesture { togglePlayback() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isCard ? "Title card. \(chapter.questionText)" : "Answer preview")
        .accessibilityIdentifier("creator.editor.preview")
        .accessibilityAction { togglePlayback() }
        .overlay(alignment: .topLeading) {
            VStack(spacing: 0) {
                historyButton(undo: true)
                historyButton(undo: false)
            }
            .background(FiveQColor.surface, in: Capsule())
            .overlay { Capsule().strokeBorder(FiveQColor.divider) }
            .padding(7)
        }
        .overlay(alignment: .topTrailing) {
            Button {
                stopDemo()
                playback.pause()
                preview()
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.body.weight(.medium))
                    .frame(width: 44, height: 44)
                    .background(FiveQColor.surface, in: Circle())
                    .overlay { Circle().strokeBorder(FiveQColor.divider) }
            }
            .accessibilityLabel("Preview")
            .accessibilityIdentifier("creator.preview")
            .disabled(model.firstChapterNeedingRecordingID != nil || model.publisher.isPreparing)
            .padding(7)
        }
        .overlay(alignment: .bottom) {
            PublishingStrip(model: model)
                .padding(.horizontal, 12)
        }
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Answer \(index + 1) of \(recipe.chapters.count)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(FiveQColor.action)
                Text(chapter.questionText)
                    .font(.subheadline)
                    .foregroundStyle(FiveQColor.ink)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            transport
            AnswerTimeline(chapters: recipe.chapters, mediaRoot: mediaRoot, time: playhead,
                           onScrub: { move(to: $0, selecting: false) },
                           onSelect: { move(to: $0, selecting: true) }, expanded: true)
            HStack {
                Label(isCard ? "Title Card" : "Video", systemImage: isCard ? "textformat" : "video")
                    .font(.headline)
                Spacer()
                let milliseconds = isCard ? range.titleRange.duration : range.answerRange.duration
                Text("\(Double(milliseconds) / 1000, format: .number.precision(.fractionLength(1))) s")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(FiveQColor.secondary)
            }
            .padding(.horizontal, 8)
            ScrollView {
                VStack(spacing: 0) {
                    if isCard {
                        ForEach(CardTool.allCases, id: \.self) { choice in
                            toolRow(choice.label(isLast: isLast), .card(choice))
                        }
                    } else {
                        ForEach(ClipTool.allCases, id: \.self) { choice in
                            if choice != .cover || model.recipe.chapters.first?.id == chapter.id {
                                toolRow(choice.label, .video(choice))
                            }
                        }
                        toolRow(isLast ? "Ending" : "Transition", .card(.transition))
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(FiveQColor.surface, in: .rect(cornerRadius: 18))
            .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(FiveQColor.divider) }
            .clipShape(.rect(cornerRadius: 18))
            .id(isCard)
        }
        .padding(.top, 8)
        .disabled(model.publisher.isLocked)
    }

    private func toolRow(_ label: String, _ selection: Tool) -> some View {
        HStack(spacing: 2) {
            Text(label)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(FiveQColor.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .frame(width: 96, alignment: .leading)
            options(selection)
                .frame(maxWidth: .infinity)
        }
        .frame(minHeight: 60)
        .padding(.horizontal, 14)
        .overlay(alignment: .bottom) {
            Rectangle().fill(FiveQColor.divider).frame(height: 0.5).padding(.horizontal, 14)
        }
    }

    private var controls: some View {
        VStack(spacing: 0) {
            transport
            AnswerTimeline(chapters: recipe.chapters, mediaRoot: mediaRoot, time: playhead,
                           onScrub: { move(to: $0, selecting: false) },
                           onSelect: { move(to: $0, selecting: true) })
            if let tool {
                options(tool)
                    .frame(maxWidth: .infinity, minHeight: 72)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(FiveQColor.surface, in: .rect(cornerRadius: 16))
                    .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(FiveQColor.divider) }
                    .padding(.horizontal, 8)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            dock
        }
        .disabled(model.publisher.isLocked)
    }

    private var transport: some View {
        HStack(spacing: 8) {
            Button {
                stopDemo()
                playback.pause()
                if chapter.music == nil {
                    showMusic = true
                } else {
                    mixSnapshot = snapshot
                    showMix = true
                }
            } label: {
                let name = chapter.music.flatMap { BundledMusicLibrary.shared.track(id: $0.trackID)?.title }
                Label(name ?? "Music", systemImage: name == nil ? "music.note" : "waveform")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(FiveQColor.ink)
                    .padding(.horizontal, 11).padding(.vertical, 7)
                    .background(FiveQColor.surface, in: Capsule())
                    .overlay { Capsule().strokeBorder(FiveQColor.divider) }
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("creator.editor.music")
            Spacer(minLength: 46)
            Text("\(clock(playhead)) / \(clock(duration))")
                .monospacedDigit().font(.caption)
                .foregroundStyle(FiveQColor.secondary)
                .layoutPriority(1)
            Button {
                muted.toggle()
                playback.player.isMuted = muted
            } label: {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.subheadline).frame(width: 38, height: 44).contentShape(.rect)
            }
            .accessibilityLabel(muted ? "Unmute preview" : "Mute preview")
        }
        .padding(.leading, 14).padding(.trailing, 6)
        .frame(maxWidth: .infinity)
        .overlay {
            Button(action: togglePlayback) {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3).frame(width: 44, height: 44).contentShape(.rect)
            }
            .accessibilityLabel(playback.isPlaying ? "Pause" : "Play")
            .accessibilityIdentifier("creator.editor.play")
            .disabled(playback.isPreparing)
        }
    }

    private func clock(_ milliseconds: Int) -> String {
        let seconds = milliseconds / 1_000
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private var dock: some View {
        Group {
            if dynamicTypeSize > .large {
                ScrollView(.horizontal) {
                    dockItems.fixedSize(horizontal: true, vertical: false)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .defaultScrollAnchor(.center, for: .alignment)
                .id(isCard)
            } else {
                dockItems
            }
        }
        .padding(.vertical, 5)
    }

    private var dockItems: some View {
        HStack(spacing: 2) {
            if isCard {
                ForEach(CardTool.allCases, id: \.self) { option in
                    dockButton(.card(option), option.label(isLast: isLast), option.symbol, option.rawValue)
                }
            } else {
                ForEach(ClipTool.allCases, id: \.self) { option in
                    if option != .cover || model.recipe.chapters.first?.id == chapter.id {
                        dockButton(.video(option), option.label, option.symbol, option.rawValue)
                    }
                }
                dockButton(.card(.transition), isLast ? "Ending" : "Transition", CardTool.transition.symbol, "transition")
            }
        }
        .padding(.horizontal, 5)
    }

    private func dockButton(_ value: Tool, _ label: String, _ symbol: String, _ id: String) -> some View {
        Button {
            stopDemo()
            playback.pause()
            withAnimation(.easeOut(duration: 0.16)) {
                tool = tool == value ? nil : value
            }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 20, weight: .medium)).frame(height: 24)
                Text(label).font(.caption.weight(.medium))
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .padding(.horizontal, dynamicTypeSize > .large ? 8 : 2)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 58)
            .foregroundStyle(tool == value ? FiveQColor.action : FiveQColor.ink)
            .background(tool == value ? FiveQColor.wash : Color.clear, in: .rect(cornerRadius: 12))
            .contentShape(.rect)
        }
        .accessibilityIdentifier("creator.tool.\(id)")
        .accessibilityAddTraits(tool == value ? .isSelected : [])
    }

    @ViewBuilder private func options(_ selection: Tool) -> some View {
        switch selection {
        case let .card(option):
            CardEditingTools(chapter: chapterBinding, isLast: isLast, tool: option)
        case let .video(option):
            if let clip = Binding(chapterBinding.clip) {
                switch option {
                case .filter:
                    ClipLooks(clip: clip, mediaRoot: mediaRoot,
                              sourceTime: localTime + clip.wrappedValue.trimStartMilliseconds)
                case .crop:
                    CropChoices(crop: clip.crop)
                case .trim:
                    ClipTrimControl(clip: clip.wrappedValue, maximum: chapter.recordingLimitMilliseconds,
                                    mediaRoot: mediaRoot, sample: { frame in
                                        if frame != nil, playback.isPlaying { playback.pause() }
                                        if frame != nil || (request == nil && !playback.isPreparing) { sampleTime = frame }
                                    }, commit: applyTrim)
                case .cover:
                    coverTools
                case .replace:
                    replacementTools
                }
            }
        }
    }

    private var coverTools: some View {
        HStack(spacing: 18) {
            Button {
                playback.pause()
                playback.seek(to: range.answerRange.start + chapter.coverFrameMilliseconds)
            } label: {
                Text("Show Cover")
                    .frame(minHeight: 44).contentShape(.rect)
            }
            Button {
                playback.pause()
                chapterBinding.coverFrameMilliseconds.wrappedValue = localTime
            } label: {
                Label(localTime == chapter.coverFrameMilliseconds ? "Cover Set" : "Set Cover", systemImage: "checkmark.circle")
                    .foregroundStyle(FiveQColor.action)
                    .frame(minHeight: 44).contentShape(.rect)
            }
            .accessibilityIdentifier("creator.cover.set")
        }
        .font(.subheadline.weight(.semibold))
    }

    private var replacementTools: some View {
        HStack(spacing: 24) {
            Button {
                let index = model.recipe.chapters.firstIndex { $0.id == chapter.id } ?? 0
                cameraPrompt = CameraRecordingPrompt(
                    id: chapter.id, questionText: chapter.questionText, askerHandle: chapter.asker.handle,
                    position: index + 1, total: model.recipe.chapters.count,
                    limitMilliseconds: chapter.recordingLimitMilliseconds
                )
            } label: {
                Label("Retake", systemImage: "video")
                    .frame(minHeight: 44).contentShape(.rect)
            }
            PhotosPicker(selection: $photoItem, matching: .videos) {
                Label("Replace", systemImage: "photo.on.rectangle")
                    .frame(minHeight: 44).contentShape(.rect)
            }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(FiveQColor.action)
        .frame(minHeight: 44)
    }

    private var missingClip: some View {
        VStack(spacing: 20) {
            Text("@\(chapter.asker.handle)").foregroundStyle(FiveQColor.action)
            Text(chapter.questionText).font(.title2.bold()).multilineTextAlignment(.center)
            Button(action: resumeRecording) {
                Label("Continue Recording", systemImage: "video.fill")
            }
            .editorPrimary()
            PhotosPicker(selection: $photoItem, matching: .videos) {
                Label("Import Answer", systemImage: "photo.on.rectangle")
                    .foregroundStyle(FiveQColor.action)
                    .frame(minHeight: 44)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var applyToAll: ((MusicSelection?) -> Void)? {
        guard model.recipe.chapters.count > 1 else { return nil }
        return { mix in applyMix(mix) }
    }

    private var mixPanel: some View {
        NavigationStack {
            Form {
                CreatorMusicSection(selection: chapterBinding.music,
                                    applyToAll: applyToAll)
            }
            .fiveQScreenBackground()
            .navigationTitle("Audio Mix")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Done") { showMix = false }
                    .accessibilityIdentifier("creator.mix.done")
            }
            .onChange(of: chapter.music) { _, music in if music == nil { showMix = false } }
        }
        .presentationDetents([.height(494), .large])
        .presentationBackground(FiveQColor.canvas)
    }

    private var chapterBinding: Binding<EditChapter> {
        let selected = chapter
        return Binding(
            get: { model.recipe.chapters.first { $0.id == selected.id } ?? selected },
            set: { update($0) }
        )
    }

    private func update(_ updated: EditChapter) {
        guard let position = model.recipe.chapters.firstIndex(where: { $0.id == updated.id }) else { return }
        let before = snapshot
        let old = model.recipe.chapters[position]
        guard updated != old else { return }
        var items = model.recipe.chapters
        items[position] = updated
        let restore = selectionTime
        let start = range.chapterStartMilliseconds
        let answer = start + updated.titleCardDurationMilliseconds
        if updated.titleEntrance != old.titleEntrance {
            request = start
            let end = updated.titleEntrance == .fade ? answer + 400 : start + 750
            demo = Demo(end: end, restore: start + updated.titleCardDurationMilliseconds / 2)
        } else if updated.transition != old.transition ||
                    updated.transitionDurationMilliseconds != old.transitionDurationMilliseconds ||
                    updated.transitionAccentColor != old.transitionAccentColor {
            let boundary = answer + (updated.clip?.durationMilliseconds ?? 0)
            request = max(answer, boundary - 600)
            let end = boundary + updated.transitionDurationMilliseconds
            demo = Demo(end: isLast ? end : end + 600, restore: min(restore, boundary - 34))
        } else if updated.titleCardDurationMilliseconds != old.titleCardDurationMilliseconds {
            request = min(restore, answer - 34)
        }
        save(items, before: before)
    }

    private func applyTrim(_ clip: ClipEdit, movingStart: Bool) {
        guard let old = chapter.clip, old != clip else { return }
        let updated = chapter.applyingTrim(clip)
        request = range.answerRange.start + (movingStart ? 0 : max(0, clip.durationMilliseconds - 34))
        update(updated)
    }

    private func applyMix(_ mix: MusicSelection?) {
        model.applyMusicToAll(mix)
    }

    private func remember(_ before: Snapshot) {
        undoStack.append(before)
        if undoStack.count > 60 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    private func save(_ items: [EditChapter], before: Snapshot) {
        guard model.recipe.chapters != items else { return }
        playback.pause()
        if model.saveEdits(items) {
            if !showMix { remember(before) }
        } else {
            request = nil
            demo = nil
        }
    }

    private func restore(undo: Bool) {
        playback.pause()
        stopDemo()
        let before = snapshot
        let priorPreview = previewKey
        guard let value = undo ? undoStack.last : redoStack.last, model.saveEdits(value.chapters) else { return }
        if undo {
            undoStack.removeLast()
            redoStack.append(before)
        } else {
            redoStack.removeLast()
            undoStack.append(before)
        }
        if previewKey == priorPreview {
            request = nil
            playback.seek(to: value.time)
        } else {
            request = value.time
        }
        tool = nil
    }

    private func move(to time: Int, selecting: Bool) {
        playback.pause()
        request = nil
        sampleTime = nil
        demo = nil
        let next = timeline.last { $0.chapterStartMilliseconds <= time }
        if selecting || next?.chapterID != chapter.id || (time < (next?.answerRange.start ?? 0)) != isCard {
            tool = nil
        }
        playback.seek(to: time)
    }

    private func togglePlayback() {
        if demo != nil {
            stopDemo()
        } else {
            tool = nil
            playback.toggle()
        }
    }

    private func stopDemo() {
        if let demo {
            self.demo = nil
            playback.pause()
            playback.seek(to: demo.restore)
        }
    }

    private func refreshPreview() async {
        guard !Task.isCancelled else { return }
        guard !recipe.chapters.isEmpty, chapter.clip != nil else { playback.stop(); return }
        let at = request ?? playhead
        request = nil
        initialized = true
        await playback.rebuild(recipe: recipe, builder: model.dependencies.compositionBuilder, at: at)
    }

    private func importMovie(_ item: PhotosPickerItem, into id: UUID) {
        importing = true
        Task {
            defer { photoItem = nil; importing = false }
            do {
                guard let movie = try await item.loadTransferable(type: TransferMovie.self) else {
                    importMessage = "The selected video is unavailable."
                    return
                }
                _ = await replaceVideo(movie.url, into: id)
            } catch {
                importMessage = "The selected video couldn’t be imported."
            }
        }
    }

    private func replaceVideo(_ url: URL, into id: UUID) async -> Bool {
        let before = snapshot
        do {
            try await model.importVideo(from: url, chapterID: id)
            if before.chapters.allSatisfy({ $0.clip != nil }) { remember(before) }
            tool = nil
            request = timeline.first(where: { $0.chapterID == id })?.answerRange.start
            importMessage = nil
            return true
        } catch {
            importMessage = (error as? VideoImportError)?.errorDescription ?? "The video couldn’t be saved."
            return false
        }
    }
}

private struct EditorPlayerView: UIViewRepresentable {
    class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var video: AVPlayerLayer { layer as! AVPlayerLayer }
    }
    let player: AVPlayer

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.video.videoGravity = .resizeAspect
        view.video.player = player
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        if view.video.player !== player { view.video.player = player }
    }
}

private struct TrimFrame: View {
    let clip: ClipEdit
    let mediaRoot: URL
    let time: Int
    @State private var frame: CGImage?
    @State private var requests: AsyncStream<Int>.Continuation?

    var body: some View {
        ZStack(alignment: .top) {
            if let frame {
                Image(decorative: frame, scale: 1).resizable().scaledToFit()
            }
            Text("\(Double(time) / 1_000, format: .number.precision(.fractionLength(2))) s")
                .monospacedDigit().font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(8).background(.black.opacity(0.75), in: Capsule()).padding(8)
        }
        .onChange(of: time) { _, time in requests?.yield(time) }
        .task(id: clip) {
            // Keep a single decoder alive during a drag. Skip queued positions
            // instead of canceling every frame before it can reach the screen.
            let (times, request) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
            requests = request
            defer { request.finish() }
            request.yield(time)
            await EditorFrames.trimFrames(clip: clip, root: mediaRoot, times: times) { frame = $0 }
        }
    }
}


struct EditorConfirmation: View {
    let title: String
    let message: String
    let action: String
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var height: CGFloat = 242

    var body: some View {
        ScrollView {
            prompt
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = ceil($0) }
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.height(height)])
        .presentationDragIndicator(.hidden)
        .presentationBackground(FiveQColor.surface)
    }

    private var prompt: some View {
        VStack(spacing: FiveQSpacing.small) {
            Text(title)
                .font(.title2.bold())
                .foregroundStyle(FiveQColor.ink)
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(FiveQColor.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, FiveQSpacing.medium)
            Button {
                dismiss()
                confirm()
            } label: {
                Text(action)
                    .font(.headline)
                    .foregroundStyle(FiveQColor.onAction)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(FiveQColor.action, in: Capsule())
            }
            Button(role: .cancel) {
                dismiss()
            } label: {
                Text("Cancel")
                    .font(.body.weight(.medium))
                    .foregroundStyle(FiveQColor.ink)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
        .multilineTextAlignment(.center)
        .buttonStyle(.plain)
        .padding(.horizontal, FiveQSpacing.large)
        .padding(.top, FiveQSpacing.xLarge)
        .padding(.bottom, FiveQSpacing.medium)
    }
}

private extension View {
    func editorPrimary() -> some View {
        font(.subheadline.weight(.bold))
            .foregroundStyle(FiveQColor.onAction)
            .padding(.horizontal, 15)
            .padding(.vertical, 9)
            .background(FiveQColor.action, in: Capsule())
            .frame(minHeight: 44)
    }
}
