@preconcurrency import AVFoundation
import FiveQDomain
import Foundation

extension MusicSelection {
    // Leave the sliders independent. When two full-scale signals could clip,
    // attenuate them by the same factor to preserve the selected balance.
    private var divisor: Double { max(1, originalAudioVolume + musicVolume) }
    var answerGain: Float { Float(originalAudioVolume / divisor) }
    var backgroundGain: Float { Float(musicVolume / divisor) }

    // The bundled recording can play at unity while no answer is audible.
    // Respect an explicit mute and keep legacy catalog mixes as saved.
    fileprivate var titleGain: Float {
        source == .bundled && musicVolume > 0 ? 1 : backgroundGain
    }
}

/// Adjacent chapters sharing a track and cue are one continuous playback.
/// All times in the envelope are absolute milliseconds on the video timeline.
struct BackgroundMusicRun {
    let chapterID: UUID
    let trackID: UUID
    let cueMilliseconds: Int
    let start: Int
    let end: Int
    private let envelope: [(time: Int, gain: Float)]

    static func runs(recipe: EditRecipe, timeline: CompositionTimeline) -> [Self] {
        let chapters = recipe.chapters
        let fade = 300
        var result: [Self] = []
        var index = 0
        while index < chapters.count {
            let first = chapters[index]
            guard let selection = first.music else {
                index += 1
                continue
            }
            func sameCue(_ next: MusicSelection?) -> Bool {
                next?.trackID == selection.trackID && next?.cueMilliseconds == selection.cueMilliseconds
            }
            let start = timeline.chapters[index].chapterStartMilliseconds
            var points: [(time: Int, gain: Float)] = [(start, 0)]
            var riseEnd = start + fade
            while index < chapters.count, let music = chapters[index].music, sameCue(music) {
                let span = timeline.chapters[index]
                let boundary = span.transitionRange.end
                index += 1
                let next = index < chapters.count ? chapters[index].music : nil
                let nextAudible = (next?.musicVolume ?? 0) > 0

                points.append((riseEnd, music.titleGain))
                if music.titleGain != music.backgroundGain {
                    // Reach the selected balance before the first spoken sample.
                    points.append((span.answerRange.start - fade, music.titleGain))
                    points.append((span.answerRange.start, music.backgroundGain))
                }

                if !nextAudible {
                    // Finish inside this chapter, including for clips shorter than the fade.
                    let fadeStart = max(span.answerRange.start, boundary - fade)
                    if points.last?.time != fadeStart { points.append((fadeStart, music.backgroundGain)) }
                    points.append((boundary, 0))
                    riseEnd = boundary + fade
                } else if sameCue(next) {
                    // Keep the cue running. Recover during the transition where
                    // possible, otherwise use the beginning of the next card.
                    let lead = music.musicVolume > 0 && next?.source == .bundled
                        ? min(fade, span.transitionRange.duration) : 0
                    let riseStart = boundary - lead
                    points.append((riseStart, music.backgroundGain))
                    riseEnd = riseStart + fade
                } else {
                    // Different tracks overlap only on the incoming title.
                    points.append((boundary, music.backgroundGain))
                    points.append((boundary + fade, 0))
                }
            }
            guard let end = points.last?.time, points.contains(where: { $0.gain > 0 }) else { continue }
            result.append(Self(
                chapterID: first.id, trackID: selection.trackID, cueMilliseconds: selection.cueMilliseconds,
                start: start, end: end, envelope: points
            ))
        }
        return result
    }

    func gain(at time: Int) -> Float {
        for (left, right) in zip(envelope, envelope.dropFirst()) where (left.time ... right.time).contains(time) {
            if time == right.time { return right.gain }
            let progress = Float(time - left.time) / Float(right.time - left.time)
            return left.gain + progress * (right.gain - left.gain)
        }
        return 0
    }

    /// Alternate between two composition tracks so repeated passages overlap
    /// briefly at the seam, even when the first pass starts near the end.
    func insert(
        source: AVAssetTrack, range: CMTimeRange, into composition: AVMutableComposition
    ) throws -> [AVMutableAudioMixInputParameters] {
        guard range.duration.isNumeric, range.duration >= time(100) else {
            throw MediaCompositionError.musicTooShort(chapterID)
        }
        let duration = Int(range.duration.convertScale(1_000, method: .roundTowardZero).value)
        guard cueMilliseconds < duration else {
            throw MediaCompositionError.musicCueExceedsSource(chapterID)
        }

        var lanes: [(track: AVMutableCompositionTrack, mix: AVMutableAudioMixInputParameters)] = []
        var laneIndex = 0
        var cursor = start
        var offset = cueMilliseconds
        var fadeIn = 0
        while cursor < end {
            try Task.checkCancellation()
            if laneIndex == lanes.count {
                guard let track = composition.addMutableTrack(
                    withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
                ) else { throw MediaCompositionError.cannotCreateCompositionTrack(chapterID) }
                lanes.append((track, AVMutableAudioMixInputParameters(track: track)))
            }
            let lane = lanes[laneIndex]
            let length = min(duration - offset, end - cursor)
            let stop = cursor + length
            let fadeOut = stop < end ? min(40, length / 2) : 0
            try lane.track.insertTimeRange(
                CMTimeRange(start: range.start + time(offset), duration: time(length)),
                of: source, at: time(cursor)
            )

            // Split the chapter envelope at each loop edge. Complementary
            // linear ramps keep the two lanes' combined gain on that envelope.
            var times: Set<Int> = [cursor, cursor + fadeIn, stop - fadeOut, stop]
            for point in envelope where cursor < point.time && point.time < stop {
                times.insert(point.time)
            }
            let sorted = times.sorted()
            func volume(_ t: Int) -> Float {
                if t < cursor + fadeIn { return gain(at: t) * Float(t - cursor) / Float(fadeIn) }
                if t > stop - fadeOut { return gain(at: t) * Float(stop - t) / Float(fadeOut) }
                return gain(at: t)
            }
            for (left, right) in zip(sorted, sorted.dropFirst()) {
                lane.mix.setVolumeRamp(
                    fromStartVolume: volume(left), toEndVolume: volume(right),
                    timeRange: CMTimeRange(start: time(left), end: time(right))
                )
            }

            cursor = stop - fadeOut
            fadeIn = fadeOut
            offset = 0
            laneIndex = 1 - laneIndex
        }
        return lanes.map(\.mix)
    }

    private func time(_ milliseconds: Int) -> CMTime {
        CMTime(value: CMTimeValue(milliseconds), timescale: 1_000)
    }
}
