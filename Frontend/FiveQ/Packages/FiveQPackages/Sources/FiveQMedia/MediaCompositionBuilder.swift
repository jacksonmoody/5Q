@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import CoreText
import Foundation
import FiveQDomain
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public extension NormalizedCrop {
    // Keep the values stored by existing drafts. These two presets represent
    // output aspect ratios, independent of the source camera's orientation.
    static let centeredFourByFive = Self(x: 0.1, y: 0, width: 0.8, height: 1)
    static let centeredSquare = Self(x: 0, y: 0.21875, width: 1, height: 0.5625)

    internal func frame(in canvas: CGRect) -> CGRect {
        let aspect: CGFloat
        switch self {
        case .centeredFourByFive: aspect = 4.0 / 5.0
        case .centeredSquare: aspect = 1
        default: return canvas
        }
        let height = canvas.width / aspect
        return CGRect(x: canvas.minX, y: canvas.midY - height / 2, width: canvas.width, height: height)
    }
}

public final class BuiltMediaComposition: @unchecked Sendable {
    public let composition: AVComposition
    public let videoComposition: AVVideoComposition
    public let audioMix: AVAudioMix
    public let timeline: CompositionTimeline
    public let coverFrameMillisecondsByChapter: [UUID: Int]

    init(
        composition: AVComposition,
        videoComposition: AVVideoComposition,
        audioMix: AVAudioMix,
        timeline: CompositionTimeline,
        coverFrameMillisecondsByChapter: [UUID: Int]
    ) {
        self.composition = composition
        self.videoComposition = videoComposition
        self.audioMix = audioMix
        self.timeline = timeline
        self.coverFrameMillisecondsByChapter = coverFrameMillisecondsByChapter
    }
}

public enum MediaCompositionError: Error, Equatable, Sendable {
    case sourceHasNoVideo(UUID)
    case sourceHasNoAudio(UUID)
    case trimExceedsSource(UUID)
    case cannotCreateCompositionTrack(UUID)
    case cannotInsertSource(UUID)
    case musicResolverUnavailable(UUID)
    case musicHasNoAudio(UUID)
    case musicCueExceedsSource(UUID)
    case musicTooShort(UUID)
    case compositionHasNoAudio
    case cannotCreateVideoComposition
}

extension MediaCompositionError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .sourceHasNoVideo:
            "A clip has no video. Replace it with another recording."
        case .sourceHasNoAudio:
            "An answer has no audio in the selected range. Adjust the trim or replace the clip."
        case .trimExceedsSource:
            "An answer ends after its video. Adjust the trim or replace the clip."
        case .cannotCreateCompositionTrack, .cannotInsertSource:
            "An answer couldn’t be added to the video. Try importing the clip again."
        case .musicResolverUnavailable:
            "This song is no longer available. Choose another track or remove the music."
        case .musicHasNoAudio, .musicTooShort:
            "This song couldn’t be played. Choose another track or remove the music."
        case .musicCueExceedsSource:
            "The saved start time is past the end of this song. Choose another track or remove the music."
        case .compositionHasNoAudio:
            "The video has no audio and therefore cannot satisfy the H.264/AAC output contract."
        case .cannotCreateVideoComposition:
            "AVFoundation could not create the filtered video composition."
        }
    }
}

/// The one canonical recipe-to-AVFoundation conversion used by both editor
/// preview and final export.
public actor MediaCompositionBuilder {
    private let mediaResolver: any LocalMediaResolving
    private let musicResolver: (any MusicAssetResolving)?

    public init(
        mediaResolver: any LocalMediaResolving,
        musicResolver: (any MusicAssetResolving)? = nil
    ) {
        self.mediaResolver = mediaResolver
        self.musicResolver = musicResolver
    }

    private struct AnswerTrack {
        let video: AVMutableCompositionTrack
        let transform: CGAffineTransform
        let size: CGSize
    }

    public func build(recipe: EditRecipe, includeEndCard: Bool = true) async throws -> BuiltMediaComposition {
        let timeline = try MediaTimelineBuilder.build(for: recipe, includeEndCard: includeEndCard)
        let composition = AVMutableComposition()
        var videoTracks: [AnswerTrack] = []
        var audioParameters: [AVMutableAudioMixInputParameters] = []

        for (index, chapter) in recipe.chapters.enumerated() {
            guard let clip = chapter.clip else {
                throw MediaTimelineValidationError.missingClip(chapter.id)
            }
            let chapterTimeline = timeline.chapters[index]
            let sourceURL = try await mediaResolver.url(for: clip.source)
            let source = AVURLAsset(url: sourceURL)
            guard let sourceVideo = try await source.loadTracks(withMediaType: .video).first else {
                throw MediaCompositionError.sourceHasNoVideo(chapter.id)
            }
            let videoRange = try await sourceVideo.load(.timeRange)
            let start = videoRange.start + .milliseconds(clip.trimStartMilliseconds)
            let end = videoRange.start + .milliseconds(clip.trimEndMilliseconds)
            // Older drafts rounded up to the nearest millisecond.
            guard start < videoRange.end, end <= videoRange.end + .milliseconds(1) else {
                throw MediaCompositionError.trimExceedsSource(chapter.id)
            }
            let trimRange = CMTimeRange(start: start, end: min(end, videoRange.end))
            // Two imports can share a codec and dimensions but use incompatible
            // decoder settings. Keep a separate video track for each answer so
            // seeking or exporting across the boundary never reuses its frames.
            guard let compositionVideo = composition.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid
            ) else { throw MediaCompositionError.cannotCreateCompositionTrack(chapter.id) }
            // Track matrices use a downward Y axis. Convert to Core Image's
            // upward Y axis before centering the transformed extent.
            let (transform, size) = try await sourceVideo.load(.preferredTransform, .naturalSize)
            let flipY = CGAffineTransform(scaleX: 1, y: -1)
            videoTracks.append(AnswerTrack(
                video: compositionVideo,
                transform: flipY.concatenating(transform).concatenating(flipY),
                size: size
            ))
            do {
                try appendHeldTitleFrame(
                    timeline: chapterTimeline,
                    sourceVideo: sourceVideo,
                    compositionVideo: compositionVideo,
                    trimRange: trimRange
                )
                try compositionVideo.insertTimeRange(
                    trimRange,
                    of: sourceVideo,
                    at: .milliseconds(chapterTimeline.answerRange.start)
                )
                try appendHeldTransitionFrame(
                    duration: index == recipe.chapters.count - 1
                        ? timeline.durationMilliseconds - chapterTimeline.answerRange.end
                        : chapterTimeline.transitionRange.duration,
                    timeline: chapterTimeline,
                    sourceVideo: sourceVideo,
                    compositionVideo: compositionVideo,
                    trimRange: trimRange
                )
            } catch {
                throw MediaCompositionError.cannotInsertSource(chapter.id)
            }

            if let sourceAudio = try await source.loadTracks(withMediaType: .audio).first,
               let segment = AnswerAudioSegment(
                videoTrim: trimRange,
                audio: try await sourceAudio.load(.timeRange),
                answerStart: .milliseconds(chapterTimeline.answerRange.start)
               ) {
                guard let compositionAudio = composition.addMutableTrack(
                    withMediaType: .audio,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                ) else {
                    throw MediaCompositionError.cannotCreateCompositionTrack(chapter.id)
                }
                do {
                    try compositionAudio.insertTimeRange(
                        segment.sourceRange,
                        of: sourceAudio,
                        at: segment.insertionTime
                    )
                } catch {
                    throw MediaCompositionError.cannotInsertSource(chapter.id)
                }

                let parameters = AVMutableAudioMixInputParameters(track: compositionAudio)
                parameters.setVolume(chapter.music?.answerGain ?? 1, at: segment.insertionTime)
                audioParameters.append(parameters)
            } else if (chapter.music?.titleGain ?? 0) == 0 {
                throw MediaCompositionError.sourceHasNoAudio(chapter.id)
            }
        }

        for run in BackgroundMusicRun.runs(recipe: recipe, timeline: timeline) {
            guard let musicResolver else {
                throw MediaCompositionError.musicResolverUnavailable(run.chapterID)
            }
            let url: URL
            do {
                url = try await musicResolver.url(forTrackID: run.trackID)
            } catch {
                try Task.checkCancellation()
                throw MediaCompositionError.musicResolverUnavailable(run.chapterID)
            }

            let asset = AVURLAsset(url: url)
            do {
                guard let source = try await asset.loadTracks(withMediaType: .audio).first else {
                    throw MediaCompositionError.musicHasNoAudio(run.chapterID)
                }
                let range = try await source.load(.timeRange)
                audioParameters += try run.insert(source: source, range: range, into: composition)
            } catch let error as MediaCompositionError {
                throw error
            } catch {
                try Task.checkCancellation()
                throw MediaCompositionError.musicHasNoAudio(run.chapterID)
            }
        }

        guard !audioParameters.isEmpty else {
            throw MediaCompositionError.compositionHasNoAudio
        }

        // End on a complete video frame. A fractional last frame changes
        // the MP4's average rate on short cuts. Round up to keep all audio.
        let renderDuration = CMTime.milliseconds(timeline.durationMilliseconds).convertScale(
            CMTimeScale(MediaOutputContract.framesPerSecond), method: .roundAwayFromZero
        )
        // AVFoundation can discard empty time appended to the end of an
        // asset. Extend the last video frame alone, keeping audio at 1x.
        guard let compositionVideo = videoTracks.last?.video else {
            throw MediaCompositionError.cannotCreateVideoComposition
        }
        let videoEnd = compositionVideo.timeRange.end
        if videoEnd < renderDuration {
            let frameDuration = CMTime(value: 1, timescale: renderDuration.timescale)
            let start = max(.zero, videoEnd - frameDuration)
            compositionVideo.scaleTimeRange(
                CMTimeRange(start: start, end: videoEnd),
                toDuration: renderDuration - start
            )
        }

        let videoComposition = try makeVideoComposition(
            tracks: videoTracks, renderDuration: renderDuration,
            recipe: recipe,
            timeline: timeline
        )
        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = audioParameters

        let covers = Dictionary(uniqueKeysWithValues: zip(recipe.chapters, timeline.chapters).map { chapter, item in
            (chapter.id, item.answerRange.start + chapter.coverFrameMilliseconds)
        })

        return BuiltMediaComposition(
            composition: composition.copy() as! AVComposition,
            videoComposition: videoComposition,
            audioMix: audioMix.copy() as! AVAudioMix,
            timeline: timeline,
            coverFrameMillisecondsByChapter: covers
        )
    }

    private func appendHeldTransitionFrame(
        duration: Int,
        timeline: ChapterTimeline,
        sourceVideo: AVAssetTrack,
        compositionVideo: AVMutableCompositionTrack,
        trimRange: CMTimeRange
    ) throws {
        guard duration > 0 else { return }
        let oneFrame = CMTime(
            value: 1,
            timescale: CMTimeScale(MediaOutputContract.framesPerSecond)
        )
        let frameDuration = min(oneFrame, trimRange.duration)
        let frameRange = CMTimeRange(
            start: trimRange.end - frameDuration,
            duration: frameDuration
        )
        let insertionTime = CMTime.milliseconds(timeline.transitionRange.start)
        try compositionVideo.insertTimeRange(frameRange, of: sourceVideo, at: insertionTime)
        compositionVideo.scaleTimeRange(
            CMTimeRange(start: insertionTime, duration: frameDuration),
            toDuration: .milliseconds(duration)
        )
    }

    private func appendHeldTitleFrame(
        timeline: ChapterTimeline,
        sourceVideo: AVAssetTrack,
        compositionVideo: AVMutableCompositionTrack,
        trimRange: CMTimeRange
    ) throws {
        let oneFrame = CMTime(
            value: 1,
            timescale: CMTimeScale(MediaOutputContract.framesPerSecond)
        )
        let frameDuration = min(oneFrame, trimRange.duration)
        let insertionTime = CMTime.milliseconds(timeline.titleRange.start)
        try compositionVideo.insertTimeRange(
            CMTimeRange(start: trimRange.start, duration: frameDuration),
            of: sourceVideo,
            at: insertionTime
        )
        compositionVideo.scaleTimeRange(
            CMTimeRange(start: insertionTime, duration: frameDuration),
            toDuration: .milliseconds(timeline.titleRange.duration)
        )
    }

    private func makeVideoComposition(
        tracks: [AnswerTrack],
        renderDuration: CMTime,
        recipe: EditRecipe,
        timeline: CompositionTimeline
    ) throws -> AVVideoComposition {
        let renderSize = CGSize(width: MediaOutputContract.width, height: MediaOutputContract.height)
        let canvas = CGRect(origin: .zero, size: renderSize)
        let overlays = try Self.makeOverlays(
            recipe: recipe, timeline: timeline, canvas: canvas, renderDuration: renderDuration
        )
        let boundaries = Set(overlays.flatMap(\.boundaries)).sorted().map(CMTime.milliseconds)
        let instructions = try tracks.indices.flatMap { index -> [AnswerVideoInstruction] in
            let chapter = recipe.chapters[index]
            guard let clip = chapter.clip else {
                throw MediaTimelineValidationError.missingClip(chapter.id)
            }
            let item = timeline.chapters[index]
            let transform = tracks[index].transform
            let start = CMTime.milliseconds(item.titleRange.start)
            let end = index == tracks.count - 1 ? renderDuration : .milliseconds(item.transitionRange.end)
            let size = tracks[index].size
            let matchesAspect = size.width > 0 && size.width * renderSize.height == size.height * renderSize.width
            let unedited = transform.isIdentity && matchesAspect && clip.filter == .normal
                && clip.crop == .fullFrame && clip.fitToFrame != true
            // Separate animated intervals from held cards and unobscured video.
            // Keep the final fractional frame at the exact composition end.
            let changes = boundaries.filter { $0 > start && $0 < end }
            let times = [start] + changes + [end]
            return zip(times, times.dropFirst()).map { from, to in
                let ms = Int(from.convertScale(1_000, method: .roundTowardZero).value)
                let active = overlays.filter { $0.range.contains(ms) }
                let animated = active.contains { $0.animates(at: ms) }
                return AnswerVideoInstruction(
                    trackID: tracks[index].video.trackID, timeRange: CMTimeRange(start: from, end: to),
                    containsTweening: animated, passthrough: unedited && active.isEmpty
                ) { source, milliseconds in
                    if !animated, let card = active.last { return card.image }
                    var image = source.transformed(by: transform)
                    image = Self.apply(filter: clip.filter, to: image)
                    image = Self.apply(
                        crop: clip.crop, fitToFrame: clip.fitToFrame, backgroundColor: clip.backgroundColor,
                        to: image, renderSize: renderSize
                    )
                    for overlay in active {
                        image = overlay.composite(over: image, at: milliseconds)
                    }
                    return image.cropped(to: canvas)
                }
            }
        }
        // Held titles and transitions also run at the output cadence.
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(MediaOutputContract.framesPerSecond))
        #if os(macOS)
        // Only the Mac package supports an OS older than version 26.
        guard #available(macOS 26, *) else {
            let result = AVMutableVideoComposition()
            result.customVideoCompositorClass = AnswerVideoCompositor.self
            result.instructions = instructions
            result.renderSize = renderSize
            result.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
            result.frameDuration = frameDuration
            result.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            result.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
            result.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
            return result.copy() as! AVVideoComposition
        }
        #endif
        return AVVideoComposition(configuration: .init(
            colorPrimaries: AVVideoColorPrimaries_ITU_R_709_2,
            colorTransferFunction: AVVideoTransferFunction_ITU_R_709_2,
            colorYCbCrMatrix: AVVideoYCbCrMatrix_ITU_R_709_2,
            customVideoCompositorClass: AnswerVideoCompositor.self,
            frameDuration: frameDuration,
            instructions: instructions,
            renderSize: renderSize,
            sourceTrackIDForFrameTiming: kCMPersistentTrackID_Invalid
        ))
    }

    private static func makeOverlays(
        recipe: EditRecipe,
        timeline: CompositionTimeline,
        canvas: CGRect,
        renderDuration: CMTime
    ) throws -> [FrameOverlay] {
        var overlays: [FrameOverlay] = []
        let dissolve = 300
        for (index, chapter) in recipe.chapters.enumerated() {
            let range = timeline.chapters[index].titleRange
            let entrance = chapter.titleEntrance ?? .still
            let card = try renderTitleCard(
                chapter: chapter, position: index + 1, count: recipe.chapters.count,
                collectLines: entrance == .fade
            )
            let title = CIImage(cgImage: card.image)
            let reveal = TitleLineFade(lines: card.lines)
            // Blend into the next question without shifting speech, cover times or
            // chapter boundaries. Keep part of even a very short answer unobscured.
            let lead: Int
            if index == 0 {
                lead = 0
            } else {
                let previous = timeline.chapters[index - 1]
                lead = min(dissolve, previous.transitionRange.duration + previous.answerRange.duration / 2)
            }
            let animated = entrance != .still
            let fadeIn = animated ? (reveal?.duration ?? dissolve) : lead
            if animated {
                // First bring in the card color. Animate its text against a solid
                // background until the first frame of the answer is revealed.
                let background = title.cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
                    .clampedToExtent().cropped(to: canvas)
                overlays.append(FrameOverlay(
                    image: background, range: (range.start - lead) ..< (range.start + fadeIn),
                    fadeIn: lead, fadeOut: 0
                ))
            }
            overlays.append(FrameOverlay(
                image: title, range: (animated ? range.start : range.start - lead) ..< range.end,
                fadeIn: fadeIn, fadeOut: dissolve, slide: entrance == .slide, reveal: reveal
            ))
        }
        if let start = timeline.chapters.last?.transitionRange.end, start < timeline.durationMilliseconds {
            let end = timeline.durationMilliseconds
            let fade = 400
            // Resolve to solid black on the last displayed frame, before the
            // exclusive end timestamp. Never dissolve back to the held answer.
            let lastFrameTime = CMTime(value: renderDuration.value - 1, timescale: renderDuration.timescale)
            let lastFrame = Int(lastFrameTime.convertScale(1_000, method: .roundTowardZero).value)
            overlays.append(FrameOverlay(
                image: try endCard(in: canvas),
                range: start ..< end, fadeIn: fade, fadeOut: 0
            ))
            overlays.append(FrameOverlay(
                image: CIImage(color: .black).cropped(to: canvas),
                range: end - fade ..< end, fadeIn: lastFrame - (end - fade), fadeOut: 0
            ))
        }
        return overlays
    }

    /// Use the same transparent logo asset as the app's navigation bars.
    private static func endCard(in frame: CGRect) throws -> CIImage {
        #if canImport(UIKit)
        let logo = UIImage(named: "logo")?.cgImage
        #elseif canImport(AppKit)
        let logo = NSImage(named: "logo")?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
        guard let logo, let context = CGContext(
            data: nil, width: Int(frame.width), height: Int(frame.height), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw MediaCompositionError.cannotCreateVideoComposition }

        context.setFillColor(CGColor(srgbRed: 40.0 / 255, green: 111.0 / 255, blue: 169.0 / 255, alpha: 1))
        context.fill(frame)
        let white = CGColor(gray: 1, alpha: 1)
        let width: CGFloat = 448
        let height = width * CGFloat(logo.height) / CGFloat(logo.width)
        let mark = CGRect(x: frame.midX - width / 2, y: frame.midY + 52 - height / 2, width: width, height: height)
        context.saveGState()
        context.clip(to: mark, mask: logo)
        context.setFillColor(white)
        context.fill(mark)
        context.restoreGState()

        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "5q.io", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("AvenirNext-DemiBold" as CFString, 64, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): white,
        ]))
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        context.textPosition = CGPoint(x: frame.midX - bounds.midX, y: mark.minY - 42 - bounds.maxY)
        CTLineDraw(line, context)
        guard let image = context.makeImage() else { throw MediaCompositionError.cannotCreateVideoComposition }
        return CIImage(cgImage: image)
    }

    /// The editor and both AVFoundation paths use this same settled card.
    /// Position is one-based, matching the numbering in the published video.
    public static func titleCardPreview(
        chapter: EditChapter,
        position: Int,
        count: Int
    ) throws -> CGImage {
        try renderTitleCard(chapter: chapter, position: position, count: count, collectLines: false).image
    }

    private static func renderTitleCard(
        chapter: EditChapter, position: Int, count: Int, collectLines: Bool
    ) throws -> (image: CGImage, lines: [CGRect]) {
        var lines: [CGRect] = []
        let frame = CGRect(x: 0, y: 0, width: MediaOutputContract.width, height: MediaOutputContract.height)
        let palette = TitlePalette(theme: chapter.theme, accentColor: chapter.resolvedTitleColor)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: Int(frame.width), height: Int(frame.height),
            bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw MediaCompositionError.cannotCreateVideoComposition }
        context.setFillColor(palette.background)
        context.fill(frame)

        var alignment: CTTextAlignment = chapter.resolvedTitleAlignment == .leading ? .natural : .center
        let style = withUnsafePointer(to: &alignment) { pointer in
            var setting = CTParagraphStyleSetting(
                spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: pointer
            )
            return CTParagraphStyleCreate(&setting, 1)
        }
        func draw(
            _ text: String, font: String, size: Int, color: CGColor,
            y: CGFloat, height: CGFloat, singleLine: Bool = false
        ) {
            // Protect the question and handle from the side crop on tall phones.
            let inset = frame.width * 0.15
            let width = frame.width - 2 * inset
            let constraint = CGSize(width: width, height: 8_192)
            for points in stride(from: size, through: 14, by: -2) {
                let string = NSAttributedString(string: text, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String):
                        CTFontCreateWithName(font as CFString, CGFloat(points), nil),
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
                    NSAttributedString.Key(kCTParagraphStyleAttributeName as String): style,
                ])
                // Measure the full handle before fitting it. A wrapped @handle
                // can otherwise crowd both the question and the chapter number.
                if singleLine && points > 14 {
                    let line = CTLineCreateWithAttributedString(string)
                    if CTLineGetTypographicBounds(line, nil, nil, nil) > Double(width) { continue }
                }
                let setter = CTFramesetterCreateWithAttributedString(string)
                let range = CFRange(location: 0, length: 0)
                let measured = CTFramesetterSuggestFrameSizeWithConstraints(setter, range, nil, constraint, nil)
                guard measured.height <= height || points == 14 else { continue }
                let textHeight = ceil(measured.height) + 8
                let rect = CGRect(x: inset, y: y - textHeight / 2, width: width, height: textHeight)
                let path = CGPath(rect: rect, transform: nil)
                context.saveGState()
                // Keep unusual combining marks inside their own text block.
                let block = CGRect(x: inset - 4, y: y - height / 2 - 4, width: width + 8, height: height + 8)
                let textFrame = CTFramesetterCreateFrame(setter, range, path, nil)
                context.clip(to: block)
                CTFrameDraw(textFrame, context)
                context.restoreGState()
                if collectLines {
                    lines.append(contentsOf: lineRegions(in: textFrame, origin: rect.origin, clip: block.integral))
                }
                return
            }
        }
        // On a wide, unfolded screen, aspect fill crops the top and bottom
        // of the portrait export. Keep all three lines in its central area.
        draw("QUESTION \(position) OF \(count)", font: "AvenirNext-DemiBold", size: 34,
             color: palette.secondaryText, y: frame.midY + 248, height: 54)
        draw("@\(chapter.asker.handle)", font: "AvenirNext-Medium", size: 42,
             color: palette.secondaryText, y: frame.midY + 184, height: 64, singleLine: true)
        let question = chapter.questionText.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let questionFont = switch chapter.titleFont ?? .classic {
        case .classic: "AvenirNext-Bold"
        case .rounded: "ArialRoundedMTBold"
        case .serif: "Georgia-Bold"
        case .mono: "Menlo-Bold"
        }
        draw(question, font: questionFont, size: 76,
             color: palette.primaryText, y: frame.midY, height: 276)

        guard let image = context.makeImage() else { throw MediaCompositionError.cannotCreateVideoComposition }
        return (image, lines)
    }

    // Core Text's fitted line breaks include font fallback, alignment and wrapping.
    // Slice the single rendered card at pixel boundaries below each baseline.
    private static func lineRegions(in frame: CTFrame, origin: CGPoint, clip: CGRect) -> [CGRect] {
        let lines = CTFrameGetLines(frame) as! [CTLine]
        guard !lines.isEmpty else { return [] }
        guard lines.count > 1 else { return [clip] }
        var origins = Array(repeating: CGPoint.zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        var top = clip.maxY
        var regions = [CGRect]()
        for (index, line) in lines.enumerated() {
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, nil, &descent, nil)
            let baseline = origin.y + origins[index].y
            let bottom = index == lines.count - 1 ? clip.minY : max(clip.minY, floor(baseline - descent))
            guard bottom < top else { continue }
            regions.append(CGRect(x: clip.minX, y: bottom, width: clip.width, height: top - bottom))
            top = bottom
        }
        return regions
    }

    /// Reuse the export color pipeline for the selected trim edge and the filter thumbnails.
    /// The image generator has already applied the source track's orientation.
    public static func editorFrame(
        _ source: CGImage, filter: VideoFilter, crop: NormalizedCrop,
        fitToFrame: Bool? = nil, backgroundColor: TransitionAccentColor? = nil,
        size: CGSize, context: CIContext
    ) -> CGImage? {
        let filtered = apply(filter: filter, to: CIImage(cgImage: source))
        let output = apply(
            crop: crop, fitToFrame: fitToFrame, backgroundColor: backgroundColor,
            to: filtered, renderSize: size
        )
        return context.createCGImage(output, from: CGRect(origin: .zero, size: size))
    }

    private static func apply(filter: VideoFilter, to image: CIImage) -> CIImage {
        switch filter {
        case .normal:
            image
        case .warm:
            image.applyingFilter(
                "CITemperatureAndTint",
                parameters: [
                    "inputNeutral": CIVector(x: 6_500, y: 0),
                    "inputTargetNeutral": CIVector(x: 7_400, y: 0),
                ]
            )
        case .cool:
            image.applyingFilter(
                "CITemperatureAndTint",
                parameters: [
                    "inputNeutral": CIVector(x: 6_500, y: 0),
                    "inputTargetNeutral": CIVector(x: 5_400, y: 0),
                ]
            )
        case .vivid:
            image.applyingFilter(
                "CIColorControls",
                parameters: [
                    kCIInputSaturationKey: 1.25,
                    kCIInputContrastKey: 1.08,
                ]
            )
        case .monochrome:
            image.applyingFilter("CIPhotoEffectMono")
        }
    }

    private static func apply(
        crop: NormalizedCrop, fitToFrame: Bool?, backgroundColor: TransitionAccentColor?,
        to image: CIImage, renderSize: CGSize
    ) -> CIImage {
        let extent = image.extent
        guard !extent.isEmpty, !extent.isInfinite else { return image }
        let canvas = CGRect(origin: .zero, size: renderSize)
        // Fit always preserves the entire oriented source. Square and 4:5
        // instead fill their centered frames. Filters affect only the clip.
        let fit = fitToFrame == true
        let frame = fit ? canvas : crop.frame(in: canvas)
        if fit || frame != canvas {
            let color = backgroundColor ?? .black
            let background = CIImage(color: CIColor(cgColor: CGColor(
                srgbRed: color.redComponent, green: color.greenComponent, blue: color.blueComponent, alpha: 1
            ))).cropped(to: canvas)
            let foreground = scaled(image, in: frame, fit: fit).cropped(to: frame)
            return foreground.composited(over: background)
        }
        let cropRect = CGRect(
            x: extent.minX + extent.width * crop.x,
            y: extent.minY + extent.height * crop.y,
            width: extent.width * crop.width,
            height: extent.height * crop.height
        )
        return scaled(image.cropped(to: cropRect), in: canvas, fit: false)
    }

    private static func scaled(_ image: CIImage, in frame: CGRect, fit: Bool) -> CIImage {
        let extent = image.extent
        guard !extent.isEmpty, !extent.isInfinite else { return image }
        let widthScale = frame.width / extent.width
        let heightScale = frame.height / extent.height
        let scale = fit ? min(widthScale, heightScale) : max(widthScale, heightScale)
        let x = frame.midX - extent.midX * scale
        let y = frame.midY - extent.midY * scale
        return image.transformed(by: CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: x, ty: y))
    }
}

private struct TitleLineFade: Sendable {
    let lines: [CGRect]
    let lineDuration = 600
    let stagger: Int

    init?(lines: [CGRect]) {
        guard !lines.isEmpty else { return nil }
        self.lines = lines
        // Keep even the longest question readable on a 2.5-second card.
        stagger = min(200, 750 / max(1, lines.count - 1))
    }

    var duration: Int { lineDuration + (lines.count - 1) * stagger }

    func composite(_ card: CIImage, over background: CIImage, elapsed: Int) -> CIImage {
        var result = background
        for (index, rect) in lines.enumerated() {
            let age = elapsed - index * stagger
            guard age > 0 else { break }
            let line = card.cropped(to: rect)
            let visible: CIImage
            if age >= lineDuration {
                visible = line
            } else {
                // Ease both ends and blend in display space. A linear-light
                // dissolve makes white lettering jump on dark backgrounds.
                let t = Double(age) / Double(lineDuration)
                let opacity = t * t * (3 - 2 * t)
                visible = background.cropped(to: rect)
                    .applyingFilter("CILinearToSRGBToneCurve")
                    .applyingFilter("CIDissolveTransition", parameters: [
                        kCIInputTargetImageKey: line.applyingFilter("CILinearToSRGBToneCurve"),
                        kCIInputTimeKey: opacity,
                    ])
                    .applyingFilter("CISRGBToneCurveToLinear")
            }
            result = visible.composited(over: result)
        }
        return result
    }
}

private struct FrameOverlay: Sendable {
    let image: CIImage
    let range: Range<Int>
    let fadeIn: Int
    let fadeOut: Int
    var slide = false
    var reveal: TitleLineFade? = nil

    var boundaries: [Int] {
        [range.lowerBound, range.lowerBound + fadeIn, range.upperBound - fadeOut, range.upperBound]
    }

    func animates(at milliseconds: Int) -> Bool {
        milliseconds < range.lowerBound + fadeIn || milliseconds >= range.upperBound - fadeOut
    }

    func composite(over background: CIImage, at milliseconds: Int) -> CIImage {
        let elapsed = milliseconds - range.lowerBound
        let remaining = range.upperBound - milliseconds
        let opacity: Double
        if elapsed < fadeIn {
            // After the reveal the settled card holds and dissolves as one image.
            if let reveal { return reveal.composite(image, over: background, elapsed: elapsed) }
            opacity = Double(elapsed) / Double(fadeIn)
        } else if remaining < fadeOut {
            opacity = Double(remaining) / Double(fadeOut)
        } else {
            return image
        }
        var target = image
        if slide {
            // Rise on entry and return down on exit. Extend the edges so the
            // translation never exposes a sliver of the held video frame.
            let remainingFraction = CGFloat(1 - opacity)
            let offset = -72 * remainingFraction * remainingFraction
            target = image.clampedToExtent()
                .transformed(by: CGAffineTransform(translationX: 0, y: offset))
                .cropped(to: image.extent)
        }
        return background.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: target,
            kCIInputTimeKey: opacity,
        ])
    }
}

struct TitlePalette {
    let background: CGColor
    let primaryText: CGColor
    let secondaryText: CGColor

    init(theme: TitleCardTheme, accentColor: TransitionAccentColor) {
        switch theme {
        case .light:
            background = CGColor(srgbRed: 0.965, green: 0.980, blue: 0.988, alpha: 1)
            primaryText = CGColor(srgbRed: 0.078, green: 0.129, blue: 0.169, alpha: 1)
            secondaryText = CGColor(srgbRed: 0.31, green: 0.38, blue: 0.44, alpha: 1)
        case .dark:
            background = CGColor(srgbRed: 0.047, green: 0.094, blue: 0.125, alpha: 1)
            primaryText = CGColor(gray: 1, alpha: 1)
            secondaryText = CGColor(srgbRed: 0.718, green: 0.784, blue: 0.827, alpha: 1)
        case .accent:
            background = CGColor(
                srgbRed: CGFloat(accentColor.redComponent),
                green: CGFloat(accentColor.greenComponent),
                blue: CGFloat(accentColor.blueComponent),
                alpha: 1
            )
            let foregroundGray: CGFloat = accentColor.usesDarkForeground ? 0 : 1
            primaryText = CGColor(gray: foregroundGray, alpha: 1)
            secondaryText = CGColor(gray: foregroundGray, alpha: 1)
        }
    }
}

private extension CMTime {
    static func milliseconds(_ value: Int) -> CMTime {
        CMTime(value: CMTimeValue(value), timescale: 1_000)
    }
}
