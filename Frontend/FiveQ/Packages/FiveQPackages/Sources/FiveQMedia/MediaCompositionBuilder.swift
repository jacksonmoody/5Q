@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import CoreText
import Foundation
import FiveQDomain
import QuartzCore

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
        case let .sourceHasNoVideo(chapterID):
            "The source clip for chapter \(chapterID) has no video track."
        case let .sourceHasNoAudio(chapterID):
            "The source clip for chapter \(chapterID) has no audio track and no chapter music."
        case let .trimExceedsSource(chapterID):
            "The trim range for chapter \(chapterID) exceeds the source duration."
        case let .cannotCreateCompositionTrack(chapterID):
            "AVFoundation could not create a composition track for chapter \(chapterID)."
        case let .cannotInsertSource(chapterID):
            "AVFoundation could not insert the source media for chapter \(chapterID)."
        case let .musicResolverUnavailable(chapterID):
            "Chapter \(chapterID) selects music, but no music resolver is configured."
        case let .musicHasNoAudio(chapterID):
            "The selected music for chapter \(chapterID) has no audio track."
        case let .musicCueExceedsSource(chapterID):
            "The music cue for chapter \(chapterID) exceeds the selected track."
        case let .musicTooShort(chapterID):
            "The selected music for chapter \(chapterID) is too short from its cue."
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

    public func build(recipe: EditRecipe) async throws -> BuiltMediaComposition {
        let timeline = try MediaTimelineBuilder.build(for: recipe)
        let composition = AVMutableComposition()
        guard let compositionVideo = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw MediaCompositionError.cannotCreateCompositionTrack(recipe.chapters[0].id)
        }
        var audioParameters: [AVMutableAudioMixInputParameters] = []
        var preferredTransforms: [UUID: CGAffineTransform] = [:]
        var hasAudio = false

        for (index, chapter) in recipe.chapters.enumerated() {
            guard let clip = chapter.clip else {
                throw MediaTimelineValidationError.missingClip(chapter.id)
            }
            let chapterTimeline = timeline.chapters[index]
            let sourceURL = try await mediaResolver.url(for: clip.source)
            let source = AVURLAsset(url: sourceURL)
            let sourceDuration = try await source.load(.duration)
            let trimRange = CMTimeRange(
                start: .milliseconds(clip.trimStartMilliseconds),
                duration: .milliseconds(clip.durationMilliseconds)
            )
            guard trimRange.end <= sourceDuration else {
                throw MediaCompositionError.trimExceedsSource(chapter.id)
            }

            guard let sourceVideo = try await source.loadTracks(withMediaType: .video).first else {
                throw MediaCompositionError.sourceHasNoVideo(chapter.id)
            }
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
                preferredTransforms[chapter.id] = try await sourceVideo.load(.preferredTransform)
                try appendHeldTransitionFrame(
                    chapter: chapter,
                    timeline: chapterTimeline,
                    sourceVideo: sourceVideo,
                    compositionVideo: compositionVideo,
                    trimRange: trimRange
                )
            } catch {
                throw MediaCompositionError.cannotInsertSource(chapter.id)
            }

            let sourceAudio = try await source.loadTracks(withMediaType: .audio).first
            if let sourceAudio {
                guard let compositionAudio = composition.addMutableTrack(
                    withMediaType: .audio,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                ) else {
                    throw MediaCompositionError.cannotCreateCompositionTrack(chapter.id)
                }
                do {
                    try compositionAudio.insertTimeRange(
                        trimRange,
                        of: sourceAudio,
                        at: .milliseconds(chapterTimeline.answerRange.start)
                    )
                } catch {
                    throw MediaCompositionError.cannotInsertSource(chapter.id)
                }

                let parameters = AVMutableAudioMixInputParameters(track: compositionAudio)
                let originalVolume = Float(chapter.music?.originalAudioVolume ?? 1)
                parameters.setVolume(originalVolume, at: .milliseconds(chapterTimeline.answerRange.start))
                audioParameters.append(parameters)
                hasAudio = true
            } else if chapter.music == nil {
                throw MediaCompositionError.sourceHasNoAudio(chapter.id)
            }

            if let music = chapter.music {
                guard let musicResolver else {
                    throw MediaCompositionError.musicResolverUnavailable(chapter.id)
                }
                let musicURL = try await musicResolver.url(forTrackID: music.trackID)
                let musicAsset = AVURLAsset(url: musicURL)
                guard let sourceMusic = try await musicAsset.loadTracks(withMediaType: .audio).first else {
                    throw MediaCompositionError.musicHasNoAudio(chapter.id)
                }
                let musicDuration = try await musicAsset.load(.duration)
                let cue = CMTime.milliseconds(music.cueMilliseconds)
                guard cue < musicDuration else {
                    throw MediaCompositionError.musicCueExceedsSource(chapter.id)
                }
                let crossfadeMilliseconds = index > 0 && recipe.chapters[index - 1].music != nil
                    ? min(300, recipe.chapters[index - 1].totalDurationMilliseconds)
                    : 0
                let insertionStartMilliseconds = chapterTimeline.chapterStartMilliseconds - crossfadeMilliseconds
                let insertionDurationMilliseconds = chapterTimeline.chapterDurationMilliseconds + crossfadeMilliseconds
                let insertionDuration = CMTime.milliseconds(insertionDurationMilliseconds)
                guard musicDuration - cue >= insertionDuration else {
                    throw MediaCompositionError.musicTooShort(chapter.id)
                }
                guard let compositionMusic = composition.addMutableTrack(
                    withMediaType: .audio,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                ) else {
                    throw MediaCompositionError.cannotCreateCompositionTrack(chapter.id)
                }
                do {
                    try compositionMusic.insertTimeRange(
                        CMTimeRange(start: cue, duration: insertionDuration),
                        of: sourceMusic,
                        at: .milliseconds(insertionStartMilliseconds)
                    )
                } catch {
                    throw MediaCompositionError.cannotInsertSource(chapter.id)
                }

                let parameters = AVMutableAudioMixInputParameters(track: compositionMusic)
                applyMusicVolumeRamps(
                    parameters: parameters,
                    volume: Float(music.musicVolume),
                    startMilliseconds: insertionStartMilliseconds,
                    durationMilliseconds: insertionDurationMilliseconds
                )
                audioParameters.append(parameters)
                hasAudio = true
            }
        }

        guard hasAudio else {
            throw MediaCompositionError.compositionHasNoAudio
        }

        if composition.duration < .milliseconds(timeline.durationMilliseconds) {
            composition.insertEmptyTimeRange(
                CMTimeRange(
                    start: composition.duration,
                    duration: .milliseconds(timeline.durationMilliseconds) - composition.duration
                )
            )
        }

        let videoComposition = try await makeVideoComposition(
            composition: composition,
            recipe: recipe,
            timeline: timeline,
            preferredTransforms: preferredTransforms
        )
        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = audioParameters

        let covers = Dictionary(uniqueKeysWithValues: zip(recipe.chapters, timeline.chapters).map { chapter, item in
            (chapter.id, item.answerRange.start + chapter.coverFrameMilliseconds)
        })

        return BuiltMediaComposition(
            composition: composition.copy() as! AVComposition,
            videoComposition: videoComposition.copy() as! AVVideoComposition,
            audioMix: audioMix.copy() as! AVAudioMix,
            timeline: timeline,
            coverFrameMillisecondsByChapter: covers
        )
    }

    private func appendHeldTransitionFrame(
        chapter: EditChapter,
        timeline: ChapterTimeline,
        sourceVideo: AVAssetTrack,
        compositionVideo: AVMutableCompositionTrack,
        trimRange: CMTimeRange
    ) throws {
        guard timeline.transitionRange.duration > 0 else { return }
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
            toDuration: .milliseconds(timeline.transitionRange.duration)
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

    private func applyMusicVolumeRamps(
        parameters: AVMutableAudioMixInputParameters,
        volume: Float,
        startMilliseconds: Int,
        durationMilliseconds: Int
    ) {
        let range = CMTimeRange(
            start: .milliseconds(startMilliseconds),
            duration: .milliseconds(durationMilliseconds)
        )
        let maximumRamp = min(300, durationMilliseconds / 2)
        guard maximumRamp > 0 else {
            parameters.setVolume(volume, at: range.start)
            return
        }

        let rampDuration = CMTime.milliseconds(maximumRamp)
        parameters.setVolumeRamp(
            fromStartVolume: 0,
            toEndVolume: volume,
            timeRange: CMTimeRange(start: range.start, duration: rampDuration)
        )
        parameters.setVolume(volume, at: range.start + rampDuration)
        parameters.setVolumeRamp(
            fromStartVolume: volume,
            toEndVolume: 0,
            timeRange: CMTimeRange(start: range.end - rampDuration, duration: rampDuration)
        )
    }

    private func makeVideoComposition(
        composition: AVComposition,
        recipe: EditRecipe,
        timeline: CompositionTimeline,
        preferredTransforms: [UUID: CGAffineTransform]
    ) async throws -> AVMutableVideoComposition {
        let renderSize = CGSize(
            width: MediaOutputContract.width,
            height: MediaOutputContract.height
        )
        let filterIntervals = zip(recipe.chapters, timeline.chapters).compactMap { chapter, item -> FilterInterval? in
            guard let clip = chapter.clip else { return nil }
            return FilterInterval(
                range: item.answerRange.start ..< item.transitionRange.end,
                filter: clip.filter,
                crop: clip.crop,
                preferredTransform: preferredTransforms[chapter.id] ?? .identity
            )
        }

        let result: AVMutableVideoComposition = try await withCheckedThrowingContinuation { continuation in
            AVMutableVideoComposition.videoComposition(
                with: composition,
                applyingCIFiltersWithHandler: { request in
                let milliseconds = Int((request.compositionTime.seconds * 1_000).rounded(.down))
                let interval = filterIntervals.first { $0.range.contains(milliseconds) }
                var image = request.sourceImage
                if let interval {
                    image = image.transformed(by: interval.preferredTransform)
                    image = Self.apply(filter: interval.filter, to: image)
                    image = Self.apply(crop: interval.crop, to: image, renderSize: renderSize)
                } else {
                    image = Self.aspectFill(image, renderSize: renderSize)
                }
                request.finish(with: image.cropped(to: CGRect(origin: .zero, size: renderSize)), context: nil)
                },
                completionHandler: { videoComposition, error in
                    if let videoComposition {
                        continuation.resume(returning: videoComposition)
                    } else if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(throwing: MediaCompositionError.cannotCreateVideoComposition)
                    }
                }
            )
        }
        result.renderSize = renderSize
        result.frameDuration = CMTime(
            value: 1,
            timescale: CMTimeScale(MediaOutputContract.framesPerSecond)
        )
        result.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        result.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        result.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        result.animationTool = makeTitleCardAnimationTool(recipe: recipe, timeline: timeline)
        return result
    }

    private func makeTitleCardAnimationTool(
        recipe: EditRecipe,
        timeline: CompositionTimeline
    ) -> AVVideoCompositionCoreAnimationTool {
        let frame = CGRect(
            x: 0,
            y: 0,
            width: MediaOutputContract.width,
            height: MediaOutputContract.height
        )
        let parentLayer = CALayer()
        parentLayer.frame = frame
        let videoLayer = CALayer()
        videoLayer.frame = frame
        parentLayer.addSublayer(videoLayer)

        for index in recipe.chapters.indices {
            let chapter = recipe.chapters[index]
            let item = timeline.chapters[index]
            let priorTransition = index > 0 ? recipe.chapters[index - 1].transition : .cut
            let timing = Self.titleCardAnimationTiming(
                priorTransition: priorTransition,
                titleRange: item.titleRange
            )

            let card = Self.makeTitleCardLayer(
                chapter: chapter,
                position: index + 1,
                count: recipe.chapters.count,
                frame: frame
            )
            card.opacity = 0
            card.add(
                Self.visibilityAnimation(
                    enterDurationMilliseconds: timing.enterDurationMilliseconds,
                    visibleDurationMilliseconds: timing.visibleDurationMilliseconds,
                    beginMilliseconds: timing.beginMilliseconds
                ),
                forKey: "fiveq-title-visibility"
            )
            parentLayer.addSublayer(card)
        }

        for index in recipe.chapters.indices {
            let chapter = recipe.chapters[index]
            let item = timeline.chapters[index]
            let isLastChapter = index == recipe.chapters.count - 1
            if let transitionColor = Self.transitionOverlayColor(
                for: chapter,
                isLastChapter: isLastChapter
            ) {
                let overlay = CALayer()
                overlay.frame = frame
                overlay.backgroundColor = CGColor(
                    srgbRed: CGFloat(transitionColor.redComponent),
                    green: CGFloat(transitionColor.greenComponent),
                    blue: CGFloat(transitionColor.blueComponent),
                    alpha: 1
                )
                overlay.opacity = 0
                overlay.add(
                    Self.dipTransitionAnimation(
                        beginMilliseconds: item.transitionRange.start,
                        durationMilliseconds: item.transitionRange.duration,
                        revealsNextChapter: !isLastChapter
                    ),
                    forKey: "fiveq-color-transition"
                )
                parentLayer.addSublayer(overlay)
            }
        }

        return AVVideoCompositionCoreAnimationTool(
            postProcessingAsVideoLayer: videoLayer,
            in: parentLayer
        )
    }

    private static func makeTitleCardLayer(
        chapter: EditChapter,
        position: Int,
        count: Int,
        frame: CGRect
    ) -> CALayer {
        let palette = TitlePalette(
            theme: chapter.theme,
            accentColor: chapter.transitionAccentColor
        )
        let container = CALayer()
        container.frame = frame
        container.backgroundColor = palette.background

        let positionLayer = CATextLayer()
        positionLayer.frame = CGRect(x: 96, y: 160, width: frame.width - 192, height: 80)
        positionLayer.string = "QUESTION \(position) OF \(count)"
        positionLayer.font = CTFontCreateWithName("AvenirNext-DemiBold" as CFString, 32, nil)
        positionLayer.fontSize = 32
        positionLayer.foregroundColor = palette.secondaryText
        positionLayer.contentsScale = 2
        container.addSublayer(positionLayer)

        let questionLayer = CATextLayer()
        questionLayer.frame = CGRect(x: 96, y: 540, width: frame.width - 192, height: 720)
        questionLayer.string = chapter.questionText
        questionLayer.font = CTFontCreateWithName("AvenirNext-Bold" as CFString, 76, nil)
        questionLayer.fontSize = 76
        questionLayer.foregroundColor = palette.primaryText
        questionLayer.alignmentMode = .center
        questionLayer.isWrapped = true
        questionLayer.truncationMode = .end
        questionLayer.contentsScale = 2
        container.addSublayer(questionLayer)

        let askerLayer = CATextLayer()
        askerLayer.frame = CGRect(x: 96, y: 1_380, width: frame.width - 192, height: 100)
        askerLayer.string = "@\(chapter.asker.handle)"
        askerLayer.font = CTFontCreateWithName("AvenirNext-Medium" as CFString, 42, nil)
        askerLayer.fontSize = 42
        askerLayer.foregroundColor = palette.secondaryText
        askerLayer.alignmentMode = .center
        askerLayer.contentsScale = 2
        container.addSublayer(askerLayer)

        return container
    }

    private static func visibilityAnimation(
        enterDurationMilliseconds: Int,
        visibleDurationMilliseconds: Int,
        beginMilliseconds: Int
    ) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        let total = max(1, enterDurationMilliseconds + visibleDurationMilliseconds)
        if enterDurationMilliseconds > 0 {
            let entered = NSNumber(value: Double(enterDurationMilliseconds) / Double(total))
            animation.values = [0, 1, 1, 0]
            animation.keyTimes = [0, entered, 0.999_999, 1]
        } else {
            animation.values = [1, 1, 0]
            animation.keyTimes = [0, 0.999_999, 1]
        }
        animation.beginTime = AVCoreAnimationBeginTimeAtZero + Double(beginMilliseconds) / 1_000
        animation.duration = Double(total) / 1_000
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        return animation
    }

    struct TitleCardAnimationTiming: Equatable, Sendable {
        let enterDurationMilliseconds: Int
        let visibleDurationMilliseconds: Int
        let beginMilliseconds: Int
    }

    static func titleCardAnimationTiming(
        priorTransition: ChapterTransition,
        titleRange: MillisecondRange
    ) -> TitleCardAnimationTiming {
        switch priorTransition {
        case .cut:
            return TitleCardAnimationTiming(
                enterDurationMilliseconds: 0,
                visibleDurationMilliseconds: titleRange.duration,
                beginMilliseconds: titleRange.start
            )
        case .crossfade:
            return TitleCardAnimationTiming(
                enterDurationMilliseconds: priorTransition.durationMilliseconds,
                visibleDurationMilliseconds: titleRange.duration,
                beginMilliseconds: titleRange.start - priorTransition.durationMilliseconds
            )
        case .colorDip:
            let leadIn = priorTransition.durationMilliseconds / 2
            return TitleCardAnimationTiming(
                enterDurationMilliseconds: 0,
                visibleDurationMilliseconds: titleRange.duration + leadIn,
                beginMilliseconds: titleRange.start - leadIn
            )
        }
    }

    static func transitionOverlayColor(
        for chapter: EditChapter,
        isLastChapter: Bool
    ) -> TransitionAccentColor? {
        switch chapter.transition {
        case .colorDip:
            chapter.transitionAccentColor
        case .crossfade where isLastChapter:
            .black
        case .cut, .crossfade:
            nil
        }
    }

    private static func dipTransitionAnimation(
        beginMilliseconds: Int,
        durationMilliseconds: Int,
        revealsNextChapter: Bool
    ) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = dipOpacityValues(revealsNextChapter: revealsNextChapter)
        animation.keyTimes = [0, 0.5, 1]
        animation.beginTime = AVCoreAnimationBeginTimeAtZero + Double(beginMilliseconds) / 1_000
        animation.duration = Double(max(1, durationMilliseconds)) / 1_000
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        return animation
    }

    static func dipOpacityValues(revealsNextChapter: Bool) -> [Double] {
        revealsNextChapter ? [0, 1, 0] : [0, 1, 1]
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

    private static func apply(crop: NormalizedCrop, to image: CIImage, renderSize: CGSize) -> CIImage {
        let extent = image.extent
        guard !extent.isEmpty, !extent.isInfinite else { return image }
        let cropRect = CGRect(
            x: extent.minX + extent.width * crop.x,
            y: extent.minY + extent.height * crop.y,
            width: extent.width * crop.width,
            height: extent.height * crop.height
        )
        return aspectFill(image.cropped(to: cropRect), renderSize: renderSize)
    }

    private static func aspectFill(_ image: CIImage, renderSize: CGSize) -> CIImage {
        let extent = image.extent
        guard !extent.isEmpty, !extent.isInfinite else { return image }
        let scale = max(renderSize.width / extent.width, renderSize.height / extent.height)
        let normalized = image.transformed(
            by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
                .scaledBy(x: scale, y: scale)
        )
        let scaledExtent = normalized.extent
        let x = (renderSize.width - scaledExtent.width) / 2
        let y = (renderSize.height - scaledExtent.height) / 2
        return normalized.transformed(by: CGAffineTransform(translationX: x, y: y))
    }
}

private struct FilterInterval: Sendable {
    let range: Range<Int>
    let filter: VideoFilter
    let crop: NormalizedCrop
    let preferredTransform: CGAffineTransform
}

struct TitlePalette {
    let background: CGColor
    let primaryText: CGColor
    let secondaryText: CGColor

    init(theme: TitleCardTheme, accentColor: TransitionAccentColor) {
        switch theme {
        case .light:
            background = CGColor(red: 0.965, green: 0.980, blue: 0.988, alpha: 1)
            primaryText = CGColor(red: 0.078, green: 0.129, blue: 0.169, alpha: 1)
            secondaryText = CGColor(red: 0.376, green: 0.451, blue: 0.514, alpha: 1)
        case .dark:
            background = CGColor(red: 0.047, green: 0.094, blue: 0.125, alpha: 1)
            primaryText = CGColor(gray: 1, alpha: 1)
            secondaryText = CGColor(red: 0.718, green: 0.784, blue: 0.827, alpha: 1)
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
