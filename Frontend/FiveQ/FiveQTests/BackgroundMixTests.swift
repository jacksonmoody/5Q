@preconcurrency import AVFoundation
import FiveQDomain
@testable import FiveQMedia
import Foundation
import Testing

private final class MixTestBundle {}

/// Reuse the six-second ocean recording for both inputs. It contains no music.
private struct MixFixture: LocalMediaResolving, MusicAssetResolving {
    let file: URL

    init() throws {
        file = try #require(Bundle(for: MixTestBundle.self).url(forResource: "FiveQSample", withExtension: "mp4"))
    }

    func url(for reference: LocalMediaReference) async throws -> URL { file }
    func url(forTrackID trackID: UUID) async throws -> URL { file }
}

private func chapter(music: MusicSelection? = nil) -> EditChapter {
    EditChapter(
        questionID: UUID(),
        questionText: "Where do you go to unwind?",
        asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"),
        clip: ClipEdit(source: LocalMediaReference(relativePath: "sample.mp4"), trimEndMilliseconds: 1_000),
        music: music
    )
}

@Test("Changing mix levels keeps the same cue playing and avoids clipping")
func backgroundGainChanges() throws {
    let id = UUID()
    let first = MusicSelection(trackID: id, musicVolume: 0.2, originalAudioVolume: 0.6)
    let next = MusicSelection(trackID: id, musicVolume: 0.5, originalAudioVolume: 1)
    let recipe = EditRecipe(chapters: [chapter(music: first), chapter(music: next)])
    let timeline = try MediaTimelineBuilder.build(for: recipe)
    let runs = BackgroundMusicRun.runs(recipe: recipe, timeline: timeline)

    #expect(runs.count == 1)
    let run = try #require(runs.first)
    #expect(first.answerGain == 0.6)
    #expect(first.backgroundGain == 0.2)
    #expect(next.answerGain + next.backgroundGain <= 1)
    #expect(next.answerGain == 2 * next.backgroundGain)
    #expect(run.gain(at: 0) == 0)
    #expect(run.gain(at: 4_000) == first.backgroundGain)
    #expect(run.gain(at: 4_150) > first.backgroundGain)
    #expect(run.gain(at: 4_150) < next.backgroundGain)
    #expect(run.gain(at: 7_000) == next.backgroundGain)
    #expect(run.gain(at: 8_000) == 0)
}

@Test("Different songs and cues crossfade only on the next title and respect silent chapters")
func backgroundTrackChanges() throws {
    let first = MusicSelection(trackID: UUID())
    let next = MusicSelection(trackID: UUID())
    let recued = MusicSelection(trackID: next.trackID, cueMilliseconds: 1_000)
    let recipe = EditRecipe(chapters: [
        chapter(music: first), chapter(music: next), chapter(music: recued), chapter(), chapter(music: first)
    ])
    let timeline = try MediaTimelineBuilder.build(for: recipe)
    let runs = BackgroundMusicRun.runs(recipe: recipe, timeline: timeline)

    try #require(runs.count == 4)
    #expect(runs.map(\.start) == [0, 4_000, 8_000, 16_000])
    #expect(runs.map(\.end) == [4_300, 8_300, 12_000, 20_000])
    #expect(runs[0].gain(at: 4_150) + runs[1].gain(at: 4_150) == first.backgroundGain)
    #expect(runs[2].cueMilliseconds == 1_000)
    #expect(runs[2].gain(at: 12_000) == 0)
}

@Test("An invalid cue or missing track can be fixed by clearing the selection")
func backgroundMusicRecovery() async throws {
    let fixture = try MixFixture()
    let builder = MediaCompositionBuilder(mediaResolver: fixture, musicResolver: fixture)
    var item = chapter(music: MusicSelection(trackID: UUID(), cueMilliseconds: 60_000))
    let recipe = EditRecipe(chapters: [item])
    await #expect(throws: MediaCompositionError.musicCueExceedsSource(item.id)) {
        try await builder.build(recipe: recipe)
    }
    let missing = MediaCompositionBuilder(mediaResolver: fixture)
    await #expect(throws: MediaCompositionError.musicResolverUnavailable(item.id)) {
        try await missing.build(recipe: recipe)
    }
    item.music = nil
    let recovered = try await missing.build(recipe: EditRecipe(chapters: [item]))
    #expect(recovered.audioMix.inputParameters.count == 1)
}

@Test("A ten-minute reel loops a short source on just two tracks")
func backgroundMusicMaximumDuration() async throws {
    let fixture = try MixFixture()
    let asset = AVURLAsset(url: fixture.file)
    let tracks = try await asset.loadTracks(withMediaType: .audio)
    let source = try #require(tracks.first)
    let range = try await source.load(.timeRange)
    let selection = MusicSelection(trackID: UUID(), cueMilliseconds: 5_900)
    let recipe = EditRecipe(chapters: (0 ..< 5).map { index in
        var item = chapter(music: selection)
        item.clip?.trimEndMilliseconds = index == 4 ? 115_000 : 117_000
        return item
    })
    let timeline = try MediaTimelineBuilder.build(for: recipe)
    let run = try #require(BackgroundMusicRun.runs(recipe: recipe, timeline: timeline).first)
    let composition = AVMutableComposition()
    let mix = try run.insert(source: source, range: range, into: composition)
    #expect(mix.count == 2)
    let duration = try await composition.load(.duration)
    #expect(timeline.durationMilliseconds == 600_000)
    #expect(duration.seconds == 598) // Keep the end card silent.
}

@Test("The exported soundtrack is audible across both cards and loops without changing duration")
func backgroundMusicRoundTrip() async throws {
    let fixture = try MixFixture()
    let builder = MediaCompositionBuilder(mediaResolver: fixture, musicResolver: fixture)
    let selection = MusicSelection(trackID: UUID(), cueMilliseconds: 1_000)
    let recipe = EditRecipe(chapters: [chapter(music: selection), chapter(music: selection)])
    let preview = try await builder.build(recipe: recipe)
    let duration = try await preview.composition.load(.duration)
    #expect(duration.seconds == 10)
    let tracks = try await preview.composition.loadTracks(withMediaType: .audio)
    var passages: [CMTimeMapping] = []
    for track in tracks {
        let segments = try await track.load(.segments)
        passages += segments.filter { !$0.isEmpty && $0.timeMapping.target.duration.seconds > 1 }.map(\.timeMapping)
    }
    passages.sort { $0.target.start < $1.target.start }
    try #require(passages.count == 2)
    #expect(abs(passages[0].source.start.seconds - 1) < 0.05)
    #expect(passages[0].target.start == .zero)
    #expect(passages[0].target.end.seconds > 4.9)
    #expect(passages[1].target.start < passages[0].target.end)
    #expect(passages[1].target.end.seconds == 8)

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let result = try await MediaExporter().export(preview, to: root.appendingPathComponent("mix.mp4"))
    let rendered = AVURLAsset(url: result.fileURL)
    let renderedDuration = try await rendered.load(.duration)
    #expect(abs(renderedDuration.seconds - 10) < 0.05)
    let extraction = try #require(AVAssetExportSession(asset: rendered, presetName: AVAssetExportPresetAppleM4A))
    let audioURL = root.appendingPathComponent("mix.m4a")
    try await extraction.export(to: audioURL, as: .m4a)
    let audio = try AVAudioFile(forReading: audioURL)
    let rate = audio.processingFormat.sampleRate
    let samples = try #require(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(rate)))
    // Neither title contains answer audio. The second window is after the loop.
    for start in [0.5, 5.5] {
        audio.framePosition = AVAudioFramePosition(start * rate)
        try audio.read(into: samples)
        let channel = try #require(samples.floatChannelData?[0])
        let peak = (0 ..< Int(samples.frameLength)).reduce(Float.zero) { max($0, abs(channel[$1])) }
        #expect(peak > 0.0005, "No exported background signal at \(start) seconds")
    }
}
