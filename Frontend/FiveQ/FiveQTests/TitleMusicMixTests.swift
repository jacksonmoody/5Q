@preconcurrency import AVFoundation
import FiveQDomain
@testable import FiveQMedia
import XCTest
@testable import FiveQ

nonisolated final class TitleMusicMixTests: XCTestCase {
    private func chapter(_ music: MusicSelection?, transition: ChapterTransition = .cut) -> EditChapter {
        EditChapter(
            questionID: UUID(), questionText: "What do you hear?",
            asker: ProfileSummary(id: UUID(), handle: "maya", displayName: "Maya"),
            clip: ClipEdit(source: LocalMediaReference(relativePath: "FiveQSample.mp4"), trimEndMilliseconds: 1_000),
            transition: transition, music: music
        )
    }

    private func runs(_ chapters: [EditChapter]) throws -> [BackgroundMusicRun] {
        let recipe = EditRecipe(chapters: chapters)
        return BackgroundMusicRun.runs(recipe: recipe, timeline: try MediaTimelineBuilder.build(for: recipe))
    }

    func testSameTrackDucksBeforeSpeechAndRecoversForEachTitle() throws {
        let first = MusicSelection(trackID: UUID(), source: .bundled, musicVolume: 0.25)
        var next = first
        next.musicVolume = 0.5
        let music = try runs([chapter(first, transition: .crossfade), chapter(next), chapter(first)])
        XCTAssertEqual(music.count, 1)
        let run = try XCTUnwrap(music.first)
        XCTAssertEqual(run.gain(at: 0), 0)
        XCTAssertEqual(run.gain(at: 300), 1)
        XCTAssertEqual(run.gain(at: 2_700), 1)
        XCTAssertEqual(run.gain(at: 2_850), 0.6, accuracy: 0.001)
        XCTAssertEqual(run.gain(at: 3_000), first.backgroundGain)
        XCTAssertEqual(first.answerGain, 0.8, accuracy: 0.001)
        XCTAssertEqual(run.gain(at: 4_000), first.backgroundGain)
        XCTAssertEqual(run.gain(at: 4_300), 1) // Restored during the transition.
        XCTAssertEqual(run.gain(at: 7_300), next.backgroundGain)
        XCTAssertEqual(run.gain(at: 8_300), next.backgroundGain)
        XCTAssertEqual(run.gain(at: 8_600), 1) // A cut starts the ramp on the next card.
        XCTAssertEqual(run.gain(at: 11_300), first.backgroundGain)
        XCTAssertEqual(run.gain(at: 12_300), 0)
    }

    func testSongChangesAndMuteRespectCardBoundaries() throws {
        let first = MusicSelection(trackID: UUID(), source: .bundled)
        let next = MusicSelection(trackID: UUID(), source: .bundled)
        let crossfade = try runs([chapter(first), chapter(next)])
        XCTAssertEqual(crossfade.count, 2)
        for t in 4_000 ... 4_300 {
            let sum = crossfade.reduce(Float.zero) { $0 + $1.gain(at: t) }
            XCTAssertGreaterThanOrEqual(sum, first.backgroundGain)
            XCTAssertLessThanOrEqual(sum, 1)
        }
        var muted = first
        muted.musicVolume = 0
        XCTAssertTrue(try runs([chapter(muted), chapter(nil)]).isEmpty)
        let continuous = try runs([chapter(first), chapter(muted), chapter(first)])
        XCTAssertEqual(continuous.count, 1)
        let run = try XCTUnwrap(continuous.first)
        for time in [4_000, 5_500, 7_900, 8_000] { XCTAssertEqual(run.gain(at: time), 0) }
        XCTAssertEqual(run.gain(at: 8_300), 1)
    }

    func testPreviewAndExportPreserveTheBundledTrackAtBothLevels() async throws {
        let track = try XCTUnwrap(BundledMusicLibrary.shared.tracks.first)
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "FiveQSample", withExtension: "mp4"))
        let builder = MediaCompositionBuilder(
            mediaResolver: RootedLocalMediaResolver(rootDirectory: sample.deletingLastPathComponent()),
            musicResolver: BundledMusicLibrary.shared
        )
        // Isolate the existing soundtrack so its gain can be measured against
        // the same passage in the original file, including after the first cut.
        let mix = MusicSelection(trackID: track.id, source: .bundled, musicVolume: 0.25, originalAudioVolume: 0)
        let preview = try await builder.build(recipe: EditRecipe(chapters: [chapter(mix), chapter(mix)]))
        let parameters = try XCTUnwrap(preview.audioMix.inputParameters.last)
        var start: Float = 0
        var end: Float = 0
        var range = CMTimeRange.invalid
        XCTAssertTrue(parameters.getVolumeRamp(
            for: CMTime(value: 2_850, timescale: 1_000), startVolume: &start, endVolume: &end, timeRange: &range
        ))
        XCTAssertEqual(start, 1)
        XCTAssertEqual(end, 0.25)
        XCTAssertEqual(range.end.seconds, 3, accuracy: 0.001)

        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let export = try await MediaExporter().export(preview, to: root.appending(path: "answers.mp4"))
        let extract = try XCTUnwrap(AVAssetExportSession(
            asset: AVURLAsset(url: export.fileURL), presetName: AVAssetExportPresetAppleM4A
        ))
        let audioURL = root.appending(path: "mix.m4a")
        try await extract.export(to: audioURL, as: .m4a)
        let original = try AVAudioFile(forReading: track.url)
        let rendered = try AVAudioFile(forReading: audioURL)
        for (time, gain) in [(1.0, 1.0), (3.1, 0.25), (5.0, 1.0), (7.1, 0.25)] {
            let ratio = try rms(rendered, at: time) / rms(original, at: time)
            XCTAssertEqual(ratio, gain, accuracy: gain * 0.25, "Unexpected music level at \(time)s")
        }
    }

    private func rms(_ file: AVAudioFile, at seconds: Double) throws -> Double {
        let rate = file.processingFormat.sampleRate
        file.framePosition = AVAudioFramePosition(seconds * rate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate * 0.5)
        ))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        return sqrt(samples.reduce(0.0) { $0 + Double($1 * $1) } / Double(samples.count))
    }
}
