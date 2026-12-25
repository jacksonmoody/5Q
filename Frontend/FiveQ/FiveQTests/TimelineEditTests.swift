import CoreGraphics
import CoreMedia
import FiveQDomain
import FiveQMedia
import Foundation
import Testing
@testable import FiveQ

@MainActor
@Suite("Timeline and trim editing")
struct TimelineEditTests {
    private let source = LocalMediaReference(relativePath: "imports/answer.mov")

    private func chapter(_ clip: ClipEdit?, transition: ChapterTransition = .cut) -> EditChapter {
        EditChapter(
            questionID: UUID(), questionText: "What's your favorite view?",
            asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"),
            clip: clip, titleCardDurationMilliseconds: 2_500, transition: transition
        )
    }

    @Test("Recording, retakes and card controls share the remaining five-minute budget")
    func recordingWithEnding() {
        let full = ClipEdit(source: source, trimEndMilliseconds: 57_500)
        var draft = EditRecipe(chapters: (0..<4).map { _ in chapter(full) } + [chapter(nil, transition: .crossfade)])
        #expect(draft.chapterLimit(for: draft.chapters[4]) == 58_000)
        #expect(draft.recordingLimit(for: draft.chapters[4]) == 55_200)
        draft.chapters[4].clip = ClipEdit(source: source, trimEndMilliseconds: 55_200)
        #expect(draft.renderedDurationMilliseconds == 300_000)
        #expect(draft.recordingLimit(for: draft.chapters[4]) == 55_200)
        draft.chapters[0].clip?.trimEndMilliseconds -= 1_000
        #expect(draft.recordingLimit(for: draft.chapters[4]) == 56_200)
        #expect(draft.chapterLimit(for: draft.chapters[0]) == 60_000)
    }

    @Test("Each trim edge respects the other handle, source bounds, title and transition")
    func trimBounds() {
        let clip = ClipEdit(
            source: source, trimStartMilliseconds: 22_000, trimEndMilliseconds: 73_000,
            sourceDurationMilliseconds: 100_000
        )
        var item = chapter(clip, transition: .crossfade)
        item.titleCardDurationMilliseconds = 5_000
        let maximum = EditRecipe(chapters: [item]).recordingLimit(for: item)
        #expect(maximum == 54_700)
        let earlier = clip.trimmed(start: -100, end: 0, maximum: maximum, movingStart: true)
        let later = clip.trimmed(start: 0, end: 110_000, maximum: maximum, movingStart: false)
        #expect(earlier.trimStartMilliseconds == 18_300)
        #expect(earlier.trimEndMilliseconds == clip.trimEndMilliseconds)
        #expect(later.trimEndMilliseconds == 76_700)
        #expect(later.trimStartMilliseconds == clip.trimStartMilliseconds)
        #expect(item.applyingTrim(earlier).totalDurationMilliseconds == 60_000)
        #expect(item.applyingTrim(later).totalDurationMilliseconds == 60_000)
        #expect(clip.trimmed(start: 80_000, end: 0, maximum: maximum, movingStart: true).durationMilliseconds == 100)
        #expect(clip.trimmed(start: 0, end: 0, maximum: maximum, movingStart: false).durationMilliseconds == 100)
        let short = ClipEdit(source: source, trimEndMilliseconds: 150, sourceDurationMilliseconds: 250)
        #expect(short.trimmed(start: -200, end: 0, maximum: maximum, movingStart: true) == short)
        #expect(short.trimmed(start: 0, end: 500, maximum: maximum, movingStart: false).trimEndMilliseconds == 250)
    }

    @Test("Shortening a legacy clip preserves its untrimmed end after saving and reopening")
    func legacyTrimRestoresSourceExtent() throws {
        let original = ClipEdit(
            source: source, trimStartMilliseconds: 500, trimEndMilliseconds: 5_500,
            filter: .warm, crop: .centeredSquare
        )
        let shorter = original.trimmed(start: 0, end: 1_500, maximum: 10_000, movingStart: false)
        let saved = try JSONEncoder().encode(shorter)
        let reopened = try JSONDecoder().decode(ClipEdit.self, from: saved)
        #expect(reopened.sourceDurationMilliseconds == 5_500)
        #expect(reopened.trimEndMilliseconds == 1_500)
        let restored = reopened.trimmed(start: 0, end: 20_000, maximum: 10_000, movingStart: false)
        #expect(restored.trimEndMilliseconds == original.trimEndMilliseconds)
        #expect(restored.trimStartMilliseconds == original.trimStartMilliseconds)
        #expect(restored.crop == original.crop)
        #expect(restored.filter == original.filter)
        #expect(restored.source == original.source)
    }

    @Test("Narrow selections give both trim handles separate 44-point touch areas")
    func trimHandleHitAreas() {
        for width: CGFloat in [0, 0.5, 2, 12, 26, 44, 325] {
            let layout = TrimHandleLayout(left: 20, right: 20 + width)
            let start = layout.hitRange(start: true)
            let end = layout.hitRange(start: false)
            #expect(start.upperBound - start.lowerBound == 44)
            #expect(end.upperBound - end.lowerBound == 44)
            #expect(start.upperBound <= end.lowerBound)
            #expect(start.contains(layout.left + 9))
            #expect(end.contains(layout.right + 27))
        }
    }

    @Test("Thumbnail positions use the video track's origin even with a nonzero first frame")
    func sourceFrameTime() {
        let origin = CMTime(value: 5, timescale: 24)
        let time = EditorFrameSource.assetTime(milliseconds: 1_250, videoStart: origin)
        #expect(time == CMTime(value: 35, timescale: 24))
        #expect(EditorFrameSource.assetTime(milliseconds: 0, videoStart: origin) == origin)
    }

    @Test("A trim keeps the selected source frame or clamps it inside the new answer")
    func coverAfterTrim() throws {
        let clip = ClipEdit(source: source, trimStartMilliseconds: 1_000, trimEndMilliseconds: 5_000)
        var original = chapter(clip)
        original.coverFrameMilliseconds = 1_500
        let moved = original.applyingTrim(clip.trimmed(start: 2_000, end: 0, maximum: 6_000, movingStart: true))
        #expect(moved.coverFrameMilliseconds == 500)
        let manifest = PublishChapterManifest(position: 1, chapter: moved)
        #expect(manifest.coverFrameMilliseconds == 500)
        #expect(manifest.titleCardDurationMilliseconds + manifest.coverFrameMilliseconds == 3_000)
        let before = original.applyingTrim(clip.trimmed(start: 2_600, end: 0, maximum: 6_000, movingStart: true))
        let after = original.applyingTrim(clip.trimmed(start: 0, end: 2_500, maximum: 6_000, movingStart: false))
        #expect(before.coverFrameMilliseconds == 0)
        #expect(after.coverFrameMilliseconds == 1_499)
        for item in [moved, before, after] {
            _ = try MediaTimelineBuilder.build(for: EditRecipe(chapters: [item]))
        }
    }

    @Test("Saved trims and covers stay with their answers when the timeline is reordered")
    func saveTrimAndReorder() throws {
        let dependencies = try AppDependencies.mock()
        let editor = CreatorModel(draftID: nil, dependencies: dependencies)
        let clip = ClipEdit(source: source, trimStartMilliseconds: 1_000, trimEndMilliseconds: 5_000)
        var first = chapter(clip, transition: .colorDip)
        first.coverFrameMilliseconds = 2_500
        let second = chapter(clip)
        editor.recipe.chapters = [first, second]
        let shorter = first.applyingTrim(clip.trimmed(start: 2_500, end: 0, maximum: 6_000, movingStart: true))
        try #require(editor.saveEdits([shorter, second]))
        let draft = try #require(try dependencies.persistence.recipe(id: editor.recipe.id))
        #expect(draft.chapters == [shorter, second])
        #expect(draft.timeline()[1].chapterStartMilliseconds == 5_300)
        #expect(draft.chapters[0].coverFrameMilliseconds == 1_000)

        try #require(editor.saveEdits([second, shorter]))
        let reordered = try #require(try dependencies.persistence.recipe(id: editor.recipe.id))
        #expect(reordered.chapters == [second, shorter])
        #expect(reordered.timeline()[1].chapterStartMilliseconds == 6_500)
        #expect(reordered.chapters[1].coverFrameMilliseconds == 1_000)
        #expect(!editor.saveEdits([second, second]))
        #expect(!editor.saveEdits([first]))
        #expect(!editor.saveEdits([first, chapter(clip)]))
        #expect(editor.recipe.chapters == [second, shorter])
        let persisted = try #require(try dependencies.persistence.recipe(id: editor.recipe.id))
        #expect(persisted.chapters == reordered.chapters)
    }

    @Test("The shortest answer stays tappable and its transition belongs to the outgoing clip")
    func segmentBoundaries() throws {
        let first = chapter(ClipEdit(source: source, trimEndMilliseconds: 100), transition: .colorDip)
        let second = chapter(ClipEdit(source: source, trimEndMilliseconds: 3_000))
        let strip = TimelineStrip(chapters: [first, second])
        try #require(strip.segments.count == 5)
        #expect(strip.segments.map(\.id) == [
            "creator.timeline.title.1", "creator.timeline.clip.1",
            "creator.timeline.title.2", "creator.timeline.clip.2", "creator.timeline.endCard"
        ])
        #expect(strip.segments.map(\.midpoint) == [1_250, 2_550, 4_150, 6_900, 9_400])
        #expect(strip.segments[1].width >= 44)
        #expect(strip.duration == 10_400)
        for (time, index) in [
            (0, 0), (2_499, 0), (2_500, 1), (2_899, 1), (2_900, 2), (5_400, 3),
            (8_399, 3), (8_400, 4), (9_400, 4), (10_399, 4), (10_400, 4)
        ] {
            let active = strip.segments.filter { $0.contains(time: time, reelEnd: strip.duration) }
            #expect(active.map(\.id) == [strip.segments[index].id])
            #expect(strip.time(at: strip.offset(at: time)) == time)
        }
    }

    @Test("Empty, incomplete and maximum-length strips clamp scrubs and match export timing")
    func timelineExtremes() throws {
        let empty = TimelineStrip(chapters: [])
        #expect(empty.segments.isEmpty)
        #expect(empty.time(at: 250) == 0)
        let missing = TimelineStrip(chapters: [chapter(nil, transition: .crossfade)])
        #expect(missing.segments.map(\.id) == ["creator.timeline.title.1"])
        #expect(missing.duration == 2_800)
        let chapters = (0 ..< 5).map { index in
            chapter(ClipEdit(source: source, trimEndMilliseconds: index == 4 ? 55_200 : 57_200), transition: .crossfade)
        }
        let strip = TimelineStrip(chapters: chapters)
        let export = try MediaTimelineBuilder.build(for: EditRecipe(chapters: chapters))
        #expect(strip.duration == 300_000)
        #expect(strip.duration == export.durationMilliseconds)
        #expect(strip.segments.last?.start == 298_000)
        #expect(strip.segments.last?.start == export.chapters.last?.transitionRange.end)
        #expect(strip.segments.count == export.chapters.count * 2 + 1)
        #expect(strip.time(at: -500) == 0)
        #expect(strip.time(at: strip.offset(at: strip.duration) + 500) == strip.duration)
        for span in export.chapters {
            for time in [span.titleRange.start, span.titleRange.end, span.answerRange.end, span.transitionRange.end] {
                #expect(strip.time(at: strip.offset(at: time)) == time)
            }
        }
    }

    @Test("An old five-minute draft can be scrubbed and trimmed until its 5Q ending fits")
    func trimForEnding() async throws {
        let chapters = (0 ..< 5).map { _ in chapter(ClipEdit(source: source, trimEndMilliseconds: 57_500)) }
        let recipe = EditRecipe(chapters: chapters)
        let playback = EditorPlayback()
        defer { playback.stop() }
        let builder = try AppDependencies.mock().compositionBuilder
        await playback.rebuild(recipe: recipe, builder: builder, at: 301_000)
        #expect(playback.time == 301_000)
        #expect(playback.message == "Trim 2.0s to fit the five-minute limit, including the 5Q ending.")
        #expect(!playback.isPreparing)
        playback.seek(to: 270_000)
        #expect(playback.time == 270_000)
        #expect(EditorPlayback.durationWarning(for: 300_001)?.hasPrefix("Trim 0.1s ") == true)
        #expect(EditorPlayback.durationWarning(for: 300_000) == nil)
    }
}
