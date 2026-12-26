@preconcurrency import AVFoundation
import FiveQData
import FiveQDomain
@testable import FiveQMedia
import Foundation
import Testing
@testable import FiveQ

@Test("Late microphone input stays in sync and shorter audio ends before the next card")
func preservesMicrophoneOffset() throws {
    let video = CMTimeRange(start: milliseconds(200), duration: milliseconds(2_000))
    let audio = CMTimeRange(start: milliseconds(240), duration: milliseconds(1_900))

    let segment = try #require(AnswerAudioSegment(
        videoTrim: video, audio: audio, answerStart: milliseconds(3_000)
    ))

    #expect(segment.insertionTime == milliseconds(3_040))
    #expect(segment.sourceRange == audio)
    #expect(segment.insertionTime + segment.sourceRange.duration == milliseconds(4_940))
}

@Test("Trimming the answer also trims the audio, without advancing it over the title card")
func trimsBothMediaTracks() throws {
    let trim = CMTimeRange(start: milliseconds(500), duration: milliseconds(1_000))
    let audio = CMTimeRange(start: .zero, duration: milliseconds(5_000))
    let segment = try #require(AnswerAudioSegment(
        videoTrim: trim, audio: audio, answerStart: milliseconds(8_300)
    ))

    #expect(segment.insertionTime == milliseconds(8_300))
    #expect(segment.sourceRange == trim)
    let outside = CMTimeRange(start: trim.end, duration: milliseconds(400))
    #expect(AnswerAudioSegment(videoTrim: trim, audio: outside, answerStart: .zero) == nil)
}

private func milliseconds(_ value: Int64) -> CMTime {
    CMTime(value: value, timescale: 1_000)
}

@MainActor
@Test("Mute choice follows the viewer between feed and video details")
func sharedPlaybackPreference() {
    let suite = "FiveQTests.Audio.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let preference = PlaybackSoundPreference(defaults: defaults)
    let repository = InMemoryFiveQRepository()
    let playback = PlaybackCoordinator()
    let home = FeedModel(
        repository: repository, engagement: repository,
        playback: playback, soundPreference: preference
    )
    let detail = ReelDetailModel(
        repository: repository, engagement: repository,
        playback: playback, soundPreference: preference
    )

    home.toggleSound()
    #expect(!detail.isMuted)
    #expect(!playback.isMuted)
    detail.toggleSound()
    #expect(home.isMuted)
    #expect(playback.isMuted)
    #expect(PlaybackSoundPreference(defaults: defaults).isMuted)
}

private final class MediaTestBundle {}

private func answerFixture() throws -> URL {
    try #require(Bundle(for: MediaTestBundle.self).url(forResource: "FiveQSample", withExtension: "mp4"))
}

@Test("The MP4 budget scales down for short posts and leaves headroom at ten minutes")
func publishByteBudget() {
    #expect(MediaOutputContract.exportByteBudget(durationMilliseconds: 60_000) == 41_250_000)
    let maximum = MediaOutputContract.exportByteBudget(durationMilliseconds: FiveQLimits.maximumReelDurationMilliseconds)
    #expect(maximum == 412_500_000)
    #expect(maximum < FiveQLimits.maximumUploadBytes)
}

@Test("Only unobscured portrait footage bypasses the compositor")
func publishFrameIntervals() async throws {
    let file = try answerFixture()
    let builder = MediaCompositionBuilder(
        mediaResolver: RootedLocalMediaResolver(rootDirectory: file.deletingLastPathComponent())
    )
    let edits: [ClipEdit] = [
        ClipEdit(source: .init(relativePath: file.lastPathComponent), trimEndMilliseconds: 1_000),
        ClipEdit(source: .init(relativePath: file.lastPathComponent), trimEndMilliseconds: 1_000, filter: .vivid),
        ClipEdit(source: .init(relativePath: file.lastPathComponent), trimEndMilliseconds: 1_000, crop: .centeredSquare)
    ]
    let recipe = EditRecipe(chapters: edits.map { edit in
        EditChapter(
            questionID: UUID(), questionText: "Where did you go?",
            asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"),
            clip: edit, titleEntrance: .fade, transition: .crossfade
        )
    })
    let built = try await builder.build(recipe: recipe)
    let instructions = built.videoComposition.instructions
    for (left, right) in zip(instructions, instructions.dropFirst()) {
        #expect(left.timeRange.end == right.timeRange.start)
    }
    func instruction(_ ms: Int) throws -> any AVVideoCompositionInstructionProtocol {
        try #require(instructions.first { $0.timeRange.containsTime(milliseconds(Int64(ms))) })
    }
    let first = built.timeline.chapters[0]
    #expect(try instruction(100).containsTweening)
    #expect(try !instruction(2_000).containsTweening)
    #expect(try instruction(first.answerRange.start - 100).containsTweening)
    #expect(try instruction(first.answerRange.start + 100).passthroughTrackID != kCMPersistentTrackID_Invalid)
    #expect(try instruction(first.transitionRange.start + 100).containsTweening)
    for item in built.timeline.chapters.dropFirst() {
        #expect(try instruction(item.answerRange.start + 100).passthroughTrackID == kCMPersistentTrackID_Invalid)
    }
    #expect(try instruction(built.timeline.durationMilliseconds - 150).containsTweening)
}

@Test("Import, preview and MP4 export preserve an audible answer")
func answerAudioRoundTrip() async throws {
    let source = try answerFixture()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let importer = LocalVideoImporter(mediaRoot: root)
    let imported = try await importer.importVideo(from: source)
    let chapter = EditChapter(
        questionID: UUID(),
        questionText: "Where do you go to unwind?",
        asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"),
        clip: ClipEdit(source: imported.reference, trimEndMilliseconds: imported.durationMilliseconds)
    )
    let builder = MediaCompositionBuilder(mediaResolver: RootedLocalMediaResolver(rootDirectory: root))
    let preview = try await builder.build(recipe: EditRecipe(chapters: [chapter]))
    #expect(preview.videoComposition.sourceTrackIDForFrameTiming == kCMPersistentTrackID_Invalid)
    #expect(preview.videoComposition.frameDuration == CMTime(value: 1, timescale: 30))
    #expect(preview.audioMix.inputParameters.count == 1)
    let tracks = try await preview.composition.loadTracks(withMediaType: .audio)
    let track = try #require(tracks.first)
    let segments = try await track.load(.segments)
    let answer = try #require(segments.first { !$0.isEmpty })
    #expect(answer.timeMapping.target.start >= milliseconds(Int64(chapter.titleCardDurationMilliseconds)))

    try await verifyTitleFrame(asset: preview.composition, videoComposition: preview.videoComposition)
    let result = try await MediaExporter().export(preview, to: root.appendingPathComponent("answer.mp4"))
    let budget = MediaOutputContract.exportByteBudget(durationMilliseconds: preview.timeline.durationMilliseconds)
    // AVFoundation's target is approximate. Allow a margin for encoder differences.
    #expect(result.container.byteCount < budget * 12 / 10)
    #expect(result.container.isOptimizedForNetworkUse)
    #expect(result.technical.width == 1_080 && result.technical.height == 1_920)
    #expect(abs(result.technical.nominalFramesPerSecond - 30) <= 0.05)
    #expect(result.technical.audioCodec == "aac ")
    let rendered = AVURLAsset(url: result.fileURL)
    try await verifyTitleFrame(asset: rendered)
    let audioTracks = try await rendered.loadTracks(withMediaType: .audio)
    #expect(audioTracks.count == 1)
    let extraction = try #require(AVAssetExportSession(asset: rendered, presetName: AVAssetExportPresetAppleM4A))
    let audioURL = root.appendingPathComponent("answer.m4a")
    try await extraction.export(to: audioURL, as: .m4a)
    let audio = try AVAudioFile(forReading: audioURL)
    let samples = try #require(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 4096))
    var peak: Float = 0
    while audio.framePosition < audio.length {
        let remaining = audio.length - audio.framePosition
        try audio.read(into: samples, frameCount: AVAudioFrameCount(min(4096, remaining)))
        guard samples.frameLength > 0 else { break }
        guard let channel = samples.floatChannelData?[0] else { break }
        for index in 0 ..< Int(samples.frameLength) {
            peak = max(peak, abs(channel[index]))
        }
    }
    #expect(peak > 0.001, "The exported AAC stream contains no audible signal")
}

@Test("Crop presets stay centered and retain their aspect on a portrait canvas")
func answerCropFrames() {
    let canvas = CGRect(x: 0, y: 0, width: 1_080, height: 1_920)
    #expect(NormalizedCrop.fullFrame.frame(in: canvas) == canvas)
    #expect(NormalizedCrop.centeredSquare.frame(in: canvas) == CGRect(
        x: 0, y: 420, width: 1_080, height: 1_080
    ))
    #expect(NormalizedCrop.centeredFourByFive.frame(in: canvas) == CGRect(
        x: 0, y: 285, width: 1_080, height: 1_350
    ))
}

@Test("A video without audio cannot replace an answer and leaves no imported file")
func rejectsSilentAnswer() async throws {
    let source = try answerFixture()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let sourceAsset = AVURLAsset(url: source)
    let tracks = try await sourceAsset.loadTracks(withMediaType: .video)
    let video = try #require(tracks.first)
    let videoRange = try await video.load(.timeRange)
    let silent = AVMutableComposition()
    let destination = try #require(silent.addMutableTrack(
        withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid
    ))
    try destination.insertTimeRange(videoRange, of: video, at: .zero)
    let export = try #require(AVAssetExportSession(asset: silent, presetName: AVAssetExportPresetPassthrough))
    let file = root.appendingPathComponent("silent.mov")
    try await export.export(to: file, as: .mov)

    let importer = LocalVideoImporter(mediaRoot: root)
    do {
        _ = try await importer.importVideo(from: file)
        Issue.record("The importer accepted a video without an audio track.")
    } catch let failure as VideoImportError {
        #expect(failure == .noAudioTrack)
    }
    let files = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("imports").path)
    #expect(files.isEmpty)
}

private func verifyTitleFrame(asset: AVAsset, videoComposition: AVVideoComposition? = nil) async throws {
    let generator = AVAssetImageGenerator(asset: asset)
    generator.videoComposition = videoComposition
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let (frame, _) = try await generator.image(at: milliseconds(1_000))
    let width = 216
    let height = 384
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
    let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    #expect(bytes[0] < 64 && bytes[1] < 64 && bytes[2] < 64, "Expected a dark title background")
    let questionRows = (height / 3) ..< (2 * height / 3)
    let brightPixels = questionRows.reduce(0) { total, y in
        total + (0 ..< width).filter { x in bytes[(y * width + x) * 4] > 190 }.count
    }
    #expect(brightPixels > 40, "The question text should be visible in both preview and export")
    // Aspect fill on the unfolded display shows only the middle 706:1003
    // slice of a portrait frame. Check the metadata as well as the question.
    let visibleHeight = width * 706 / 1_003
    let visibleStart = (height - visibleHeight) / 2
    let visibleRows = visibleStart ..< (visibleStart + visibleHeight)
    let clipped = (0 ..< height).contains { y in
        !visibleRows.contains(y) && (0 ..< width).contains { x in
            bytes[(y * width + x) * 4] > 120
        }
    }
    #expect(!clipped, "Title text extends beyond the unfolded viewport")
}

@Test("Sub-frame cuts keep the complete answer and end on a 30 fps boundary")
func alignsFractionalAnswerDuration() async throws {
    let source = try answerFixture()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let importer = LocalVideoImporter(mediaRoot: root)
    let imported = try await importer.importVideo(from: source)
    let chapter = EditChapter(
        questionID: UUID(),
        questionText: "What do you hear?",
        asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"),
        clip: ClipEdit(
            source: imported.reference, trimStartMilliseconds: 125, trimEndMilliseconds: 1_142
        ),
        titleCardDurationMilliseconds: 2_500,
        transition: .colorDip
    )
    let builder = MediaCompositionBuilder(mediaResolver: RootedLocalMediaResolver(rootDirectory: root))
    let preview = try await builder.build(recipe: EditRecipe(chapters: [chapter]))
    let duration = try await preview.composition.load(.duration)
    #expect(preview.timeline.durationMilliseconds == 5_817)
    #expect(duration == CMTime(value: 175, timescale: 30))
    let result = try await MediaExporter().export(preview, to: root.appendingPathComponent("cut.mp4"))
    #expect(abs(result.technical.nominalFramesPerSecond - 30) <= 0.05)
}
