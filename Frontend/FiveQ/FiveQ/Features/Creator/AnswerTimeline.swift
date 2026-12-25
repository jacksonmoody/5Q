import FiveQDesign
@preconcurrency import AVFoundation
import CoreGraphics
import FiveQDomain
import FiveQMedia
import Foundation
import SwiftUI

struct AnswerTimeline: View {
    let chapters: [EditChapter]
    let mediaRoot: URL
    let time: Int
    let onScrub: (Int) -> Void
    let onSelect: (Int) -> Void
    var expanded = false
    @GestureState private var dragOrigin: CGFloat? = nil

    var body: some View {
        let strip = TimelineStrip(chapters: chapters)
        let cursor = strip.offset(at: time)
        GeometryReader { geometry in
            let center = geometry.size.width / 2
            ZStack {
                ForEach(strip.segments) { segment in
                    let left = center + segment.left - cursor
                    let selected = segment.contains(time: time, reelEnd: strip.duration)
                    TimelineThumbnail(
                        segment: segment, count: chapters.count, mediaRoot: mediaRoot,
                        nearby: left + segment.width > -center && left < 3 * center
                    )
                    .frame(width: segment.width - 3, height: expanded ? 82 : 60)
                    .clipShape(.rect(cornerRadius: 7))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(
                                selected ? FiveQColor.action : FiveQColor.divider,
                                lineWidth: selected ? 2.5 : 1
                            )
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityIdentifier(segment.id)
                    .accessibilityLabel(segment.label)
                    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { onSelect(segment.midpoint) }
                    .position(x: left + segment.width / 2, y: geometry.size.height / 2)
                }
                if strip.duration > 0 {
                    playhead(duration: strip.duration)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .background(FiveQColor.canvas)
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 4)
                    .updating($dragOrigin) { _, origin, _ in
                        if origin == nil { origin = cursor }
                    }
                    .onChanged { drag in
                        let offset = (dragOrigin ?? cursor) - drag.translation.width
                        onScrub(strip.time(at: offset))
                    }
                    .exclusively(before: SpatialTapGesture().onEnded { tap in
                        let offset = tap.location.x - center + cursor
                        if let segment = strip.segments.first(where: { $0.contains(offset: offset) }) {
                            onSelect(segment.midpoint)
                        }
                    })
            )
        }
        .frame(height: expanded ? 102 : 80)
        .environment(\.layoutDirection, .leftToRight)
        .transaction { $0.animation = nil }
    }

    private func playhead(duration: Int) -> some View {
        let seconds = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(1))
        return Capsule()
            .fill(.white)
            .frame(width: 2.5, height: expanded ? 96 : 74)
            .overlay(alignment: .top) {
                Capsule().fill(.white).frame(width: 10, height: 4)
            }
            .shadow(color: .black.opacity(0.75), radius: 1.5)
            .shadow(color: .black.opacity(0.45), radius: 0.5)
            .frame(width: 44)
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("creator.timeline.scrub")
            .accessibilityLabel("Playhead")
            .accessibilityValue("\(Double(time) / 1000, format: seconds) of \(Double(duration) / 1000, format: seconds) seconds")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: onScrub(min(duration, time + 500))
                case .decrement: onScrub(max(0, time - 500))
                @unknown default: break
                }
            }
    }
}

/// Most of the strip uses 32 points per second. Very short answers keep a
/// minimum tap target, so both seeking and playback map through the same spans.
struct TimelineStrip {
    struct Segment: Identifiable {
        enum Content {
            case title(EditChapter, number: Int)
            case answer(ClipEdit, number: Int)
            case endCard
        }

        let content: Content
        let start: Int
        let end: Int
        let midpoint: Int
        let left: CGFloat

        var id: String {
            switch content {
            case let .title(_, number): "creator.timeline.title.\(number)"
            case let .answer(_, number): "creator.timeline.clip.\(number)"
            case .endCard: "creator.timeline.endCard"
            }
        }

        var label: String {
            switch content {
            case let .title(chapter, number): "Title card \(number), \(chapter.questionText)"
            case let .answer(_, number): "Video answer \(number)"
            case .endCard: "5Q end card, fixed"
            }
        }
        // Keep long takes navigable and each of the 64 thumbnails close to portrait width.
        var width: CGFloat { min(1_920, max(44, CGFloat(end - start) * 0.032)) }

        func contains(time: Int, reelEnd: Int) -> Bool {
            time >= start && (time < end || (time == end && end == reelEnd))
        }

        func contains(offset: CGFloat) -> Bool {
            offset >= left && offset < left + width
        }
    }

    let segments: [Segment]
    var duration: Int { segments.last?.end ?? 0 }

    init(chapters: [EditChapter]) {
        let recipe = EditRecipe(chapters: chapters)
        let timeline = recipe.timeline()
        var result = [Segment]()
        func append(_ range: MillisecondRange, end: Int, content: Segment.Content) {
            guard end > range.start else { return }
            let left = result.last.map { $0.left + $0.width } ?? 0
            result.append(Segment(
                content: content, start: range.start, end: end,
                midpoint: range.start + range.duration / 2, left: left
            ))
        }
        for (index, span) in timeline.enumerated() {
            let chapter = chapters[index]
            let hasClip = span.answerRange.duration > 0
            append(span.titleRange, end: hasClip ? span.titleRange.end : span.transitionRange.end,
                   content: .title(chapter, number: index + 1))
            if hasClip, let clip = chapter.clip {
                append(span.answerRange, end: span.transitionRange.end, content: .answer(clip, number: index + 1))
            }
        }
        if let last = timeline.last, timeline.contains(where: { $0.answerRange.duration > 0 }) {
            let ending = MillisecondRange(start: last.transitionRange.end, duration: FiveQLimits.endCardDurationMilliseconds)
            append(ending, end: recipe.renderedDurationMilliseconds, content: .endCard)
        }
        segments = result
    }

    func offset(at time: Int) -> CGFloat {
        let current = min(duration, max(0, time))
        guard let span = segments.first(where: { $0.contains(time: current, reelEnd: duration) }) else { return 0 }
        return span.left + span.width * CGFloat(current - span.start) / CGFloat(span.end - span.start)
    }

    func time(at offset: CGFloat) -> Int {
        guard let span = segments.first(where: { $0.contains(offset: offset) }) else {
            return offset < 0 ? 0 : duration
        }
        let fraction = (offset - span.left) / span.width
        return span.start + Int((CGFloat(span.end - span.start) * fraction).rounded())
    }
}

private struct TimelineThumbnail: View {
    let segment: TimelineStrip.Segment
    let count: Int
    let mediaRoot: URL
    let nearby: Bool
    @State private var loaded = false

    var body: some View {
        FiveQColor.divider
            .overlay {
                if nearby || loaded {
                    switch segment.content {
                    case let .title(chapter, number):
                        TitleThumbnail(chapter: chapter, number: number, count: count)
                            .id(chapter.id)
                    case let .answer(clip, _):
                        ClipFilmstrip(clip: clip, mediaRoot: mediaRoot)
                    case .endCard:
                        Color(red: 40 / 255, green: 111 / 255, blue: 169 / 255)
                            .overlay {
                                Image("logo")
                                    .renderingMode(.template)
                                    .resizable()
                                    .scaledToFit()
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                            }
                    }
                }
            }
            .onChange(of: nearby, initial: true) { _, visible in
                // Prefetch half a screen and retain decoded frames when dragging back.
                if visible { loaded = true }
            }
    }
}

private struct TitleThumbnail: View {
    let chapter: EditChapter
    let number: Int
    let count: Int
    @State private var image: CGImage?

    private struct Artwork: Hashable {
        let question: String
        let handle: String
        let theme: TitleCardTheme
        let color: TransitionAccentColor
        let font: TitleCardFont?
        let alignment: TitleCardAlignment?
        let number: Int
        let count: Int
    }

    var body: some View {
        let key = Artwork(
            question: chapter.questionText, handle: chapter.asker.handle, theme: chapter.theme,
            color: chapter.resolvedTitleColor, font: chapter.titleFont, alignment: chapter.titleAlignment,
            number: number, count: count
        )
        GeometryReader { geometry in
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
            }
        }
        .task(id: key) {
            let rendered = await Task.detached(priority: .userInitiated) { [chapter, number, count] in
                guard let source = try? MediaCompositionBuilder.titleCardPreview(
                    chapter: chapter, position: number, count: count
                ) else { return nil as CGImage? }
                // Render just the center of the portrait card at 3x. Extend its
                // flat edges so the longest card keeps the same readable type.
                let canvas = CGRect(x: 0, y: 0, width: 480, height: 180)
                guard let background = source.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1)) else { return nil }
                guard let context = CGContext(
                    data: nil, width: Int(canvas.width), height: Int(canvas.height), bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return nil }
                let width: CGFloat = 300
                let height = width * CGFloat(source.height) / CGFloat(source.width)
                context.draw(background, in: canvas)
                context.interpolationQuality = .high
                context.draw(source, in: CGRect(
                    x: canvas.midX - width / 2, y: canvas.midY - height / 2, width: width, height: height
                ))
                return context.makeImage()
            }.value
            if !Task.isCancelled { image = rendered }
        }
    }
}

/// A shared strip of source frames for the timeline and the trim handles.
struct ClipFilmstrip: View {
    let clip: ClipEdit
    let mediaRoot: URL
    @State private var frames: [Int: CGImage] = [:]
    @State private var displayedSource: EditorFrameSource?

    private struct Samples: Hashable {
        let source: EditorFrameSource
        let start: Int
        let duration: Int
        let count: Int
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let count = min(64, max(1, Int((size.width / max(1, size.height * 9 / 16)).rounded())))
            let samples = Samples(
                source: EditorFrameSource(file: clip.source, root: mediaRoot), start: clip.trimStartMilliseconds,
                duration: clip.durationMilliseconds, count: count
            )
            HStack(spacing: 0) {
                ForEach(0 ..< count, id: \.self) { index in
                    FiveQColor.divider
                        .overlay {
                            if displayedSource == samples.source,
                               let frame = frames[index] ?? frames[0] ?? frames.values.first {
                                Image(decorative: frame, scale: 1)
                                    .resizable()
                                    .scaledToFill()
                            }
                        }
                        .frame(width: size.width / CGFloat(count), height: size.height)
                        .clipped()
                }
            }
            .task(id: samples) { await sample(samples) }
        }
        .accessibilityHidden(true)
    }

    private func sample(_ samples: Samples) async {
        // Keep old frames during a resize of this source. A retake should
        // never show or wait for thumbnails belonging to a different file.
        if displayedSource == samples.source { try? await Task.sleep(for: .milliseconds(80)) }
        guard !Task.isCancelled else { return }
        let opened = await samples.source.open()
        guard !Task.isCancelled else { return }
        guard samples.duration > 0, let opened else {
            frames.removeAll()
            displayedSource = nil
            return
        }
        let generator = AVAssetImageGenerator(asset: opened.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 144, height: 144)
        let step = Double(samples.duration) / Double(samples.count)
        let tolerance = CMTime(value: Int64(min(100, step / 3)), timescale: 1000)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        for index in 0 ..< samples.count {
            guard !Task.isCancelled else { return }
            let milliseconds = samples.start + Int((Double(index) + 0.5) * step)
            let time = EditorFrameSource.assetTime(milliseconds: milliseconds, videoStart: opened.start)
            let image = try? await generator.image(at: time).image
            guard !Task.isCancelled else { return }
            if index == 0 {
                frames.removeAll(keepingCapacity: true)
                displayedSource = samples.source
            }
            frames[index] = image
        }
    }
}
