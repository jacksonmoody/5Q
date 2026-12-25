@preconcurrency import AVFoundation
import FiveQDomain
import FiveQMedia
import Foundation
import Testing
@testable import FiveQ

private final class TimelineTestBundle {}

@MainActor
@Test("The timeline follows the latest scrub and never restores a preview after closing")
func editorPlaybackTimeline() async throws {
    let sample = try #require(Bundle(for: TimelineTestBundle.self).url(forResource: "FiveQSample", withExtension: "mp4"))
    let builder = MediaCompositionBuilder(
        mediaResolver: RootedLocalMediaResolver(rootDirectory: sample.deletingLastPathComponent())
    )
    let recipe = EditRecipe(chapters: [EditChapter(
        questionID: UUID(),
        questionText: "Where is this?",
        asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"),
        clip: ClipEdit(
            source: LocalMediaReference(relativePath: sample.lastPathComponent), trimEndMilliseconds: 2_000,
            filter: .vivid, crop: .centeredSquare
        )
    )])
    let playback = EditorPlayback()
    defer { playback.stop() }
    playback.seek(to: 1_200)
    #expect(playback.time == 1_200)
    let preparation = Task { await playback.rebuild(recipe: recipe, builder: builder, at: 2_800) }
    try await waitForTimeline { playback.time == 2_800 }
    playback.seek(to: 3_200)
    await preparation.value
    let item = try #require(playback.player.currentItem)
    #expect(item.audioMix != nil)
    #expect(item.videoComposition != nil)
    #expect(playback.time == 3_200)
    playback.seek(to: 10_000)
    #expect(playback.time == 7_000)
    playback.seek(to: -1)
    #expect(playback.time == 0)
    playback.seek(to: 3_600)
    try await waitForTimeline {
        !playback.isPreparing && abs(playback.player.currentTime().seconds - 3.6) < 0.04
    }
    #expect(playback.time == 3_600)
    #expect(!playback.isPlaying)
    #expect(playback.message == nil)

    let pending = Task { await playback.rebuild(recipe: recipe, builder: builder, at: 1_000) }
    try await waitForTimeline { playback.time == 1_000 }
    #expect(playback.player.currentItem === item)
    playback.stop()
    await pending.value
    #expect(playback.time == 0)
    #expect(playback.player.currentItem == nil)
    #expect(!playback.isPreparing)
    #expect(!playback.isPlaying)
}

@MainActor
private func waitForTimeline(_ condition: () -> Bool) async throws {
    for _ in 0 ..< 500 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(condition(), "The editor preview did not reach the requested position")
}

@MainActor
@Test("Video loops across repeated endings without overriding a pause or unmuting")
func publishedVideoLoops() async throws {
    let sample = try #require(Bundle(for: TimelineTestBundle.self).url(forResource: "FiveQSample", withExtension: "mp4"))
    let player = AVPlayer(url: sample)
    player.isMuted = true
    let loop = VideoLoop(player: player)
    defer { player.pause(); withExtendedLifetime(loop) {} }
    let item = try #require(player.currentItem)
    let duration = try await item.asset.load(.duration)
    let nearEnd = duration - CMTime(value: 300, timescale: 1_000)
    for _ in 0..<2 {
        await player.seek(to: nearEnd, toleranceBefore: .zero, toleranceAfter: .zero)
        #expect(player.currentTime().seconds > 2)
        player.play()
        try await waitForTimeline {
            let time = player.currentTime().seconds
            return time > 0.05 && time < 2 && player.rate > 0
        }
        #expect(player.isMuted)
        #expect(player.currentItem === item)
    }
    player.pause()
    await player.seek(to: duration, toleranceBefore: .zero, toleranceAfter: .zero)
    NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
    try await Task.sleep(for: .milliseconds(100))
    #expect(player.rate == 0)
    #expect(player.currentTime().seconds > 2)
}
