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
        XCTAssertEqual(run.gain(at: 2_850), 0.625, accuracy: 0.001)
        XCTAssertEqual(run.gain(at: 3_000), first.backgroundGain)
        XCTAssertEqual(first.answerGain, 1)
        XCTAssertEqual(next.answerGain, 1)
        XCTAssertEqual(first.backgroundGain, 0.25)
        XCTAssertEqual(next.backgroundGain, 0.5)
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
        let cardOnly = try XCTUnwrap(runs([chapter(muted), chapter(nil)]).first)
        XCTAssertEqual(cardOnly.gain(at: 1_000), 1)
        XCTAssertEqual(cardOnly.gain(at: 3_500), 0)
        XCTAssertEqual(cardOnly.gain(at: 5_000), 0)
        let continuous = try runs([chapter(first), chapter(muted), chapter(first)])
        XCTAssertEqual(continuous.count, 1)
        let run = try XCTUnwrap(continuous.first)
        XCTAssertEqual(run.gain(at: 4_000), first.backgroundGain)
        XCTAssertEqual(run.gain(at: 5_500), 1)
        for time in [7_000, 7_900, 8_000] { XCTAssertEqual(run.gain(at: time), 0) }
        XCTAssertEqual(run.gain(at: 8_300), 1)
    }

    func testMusicSliderLeavesVoiceAndCardsAlone() throws {
        let track = UUID()
        for level in [0.0, 0.25, 0.75, 1.0] {
            let mix = MusicSelection(trackID: track, source: .bundled, musicVolume: level, originalAudioVolume: 0.85)
            let run = try XCTUnwrap(runs([chapter(mix, transition: .crossfade), chapter(mix)]).first)
            XCTAssertEqual(mix.answerGain, 0.85)
            XCTAssertEqual(run.gain(at: 1_500), 1)
            XCTAssertEqual(run.gain(at: 3_500), Float(level))
            XCTAssertEqual(run.gain(at: 4_300), 1)
            XCTAssertEqual(run.gain(at: 7_500), Float(level))
        }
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
        let chapters = [0.25, 0, 1].map { level in
            chapter(MusicSelection(trackID: track.id, source: .bundled, musicVolume: level, originalAudioVolume: 0))
        }
        let preview = try await builder.build(recipe: EditRecipe(chapters: chapters))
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
        for (time, gain) in [(1.0, 1.0), (3.1, 0.25), (5.0, 1.0), (7.1, 0.0), (9.0, 1.0), (11.1, 1.0)] {
            let ratio = try rms(rendered, at: time) / rms(original, at: time)
            XCTAssertEqual(ratio, gain, accuracy: max(gain * 0.12, 0.01), "Unexpected music level at \(time)s")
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
