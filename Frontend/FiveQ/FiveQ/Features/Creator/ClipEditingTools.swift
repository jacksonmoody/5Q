import FiveQDesign
@preconcurrency import AVFoundation
import CoreImage
import FiveQDomain
import FiveQMedia
import Foundation
import SwiftUI

enum ClipTool: String, CaseIterable {
    case trim, filter, crop, cover, replace

    var label: String { rawValue.capitalized }

    var symbol: String {
        switch self {
        case .trim: "scissors"
        case .filter: "camera.filters"
        case .crop: "crop"
        case .cover: "photo"
        case .replace: "arrow.triangle.2.circlepath.camera"
        }
    }
}

/// Clip edits are relative to the first video frame. AVAssetImageGenerator
/// expects the position on the asset's clock, including any initial gap.
nonisolated struct EditorFrameSource: Hashable, Sendable {
    let file: LocalMediaReference
    let root: URL

    func open() async -> (asset: AVURLAsset, start: CMTime)? {
        let resolver = RootedLocalMediaResolver(rootDirectory: root)
        guard let url = try? await resolver.url(for: file), !Task.isCancelled else { return nil }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let range = try? await track.load(.timeRange), range.start.isNumeric,
              !Task.isCancelled else { return nil }
        return (asset, range.start)
    }

    static func assetTime(milliseconds: Int, videoStart: CMTime) -> CMTime {
        videoStart + CMTime(value: Int64(milliseconds), timescale: 1_000)
    }
}

nonisolated enum EditorFrames {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func trimFrames(
        clip: ClipEdit, root: URL, times: AsyncStream<Int>,
        display: @MainActor @Sendable (CGImage) -> Void
    ) async {
        guard let source = await EditorFrameSource(file: clip.source, root: root).open() else { return }
        let generator = AVAssetImageGenerator(asset: source.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1_080, height: 1_080)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for await time in times {
            guard !Task.isCancelled else { return }
            let position = EditorFrameSource.assetTime(milliseconds: time, videoStart: source.start)
            guard let (image, _) = try? await generator.image(at: position), !Task.isCancelled,
                  let rendered = MediaCompositionBuilder.editorFrame(
                    image, filter: clip.filter, crop: clip.crop,
                    fitToFrame: clip.fitToFrame, backgroundColor: clip.backgroundColor,
                    size: CGSize(width: 540, height: 960), context: context
                  ) else { continue }
            await display(rendered)
        }
    }

    static func images(
        clip: ClipEdit, root: URL, at time: Int, filters: [VideoFilter], width: Int
    ) async -> [VideoFilter: CGImage] {
        guard let source = await EditorFrameSource(file: clip.source, root: root).open() else { return [:] }
        let generator = AVAssetImageGenerator(asset: source.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: width * 2, height: width * 2)
        // An approximate edge frame can show material the user trimmed away.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let position = EditorFrameSource.assetTime(milliseconds: time, videoStart: source.start)
        guard let (frame, _) = try? await generator.image(at: position),
              !Task.isCancelled else { return [:] }
        var images: [VideoFilter: CGImage] = [:]
        for filter in filters where !Task.isCancelled {
            images[filter] = MediaCompositionBuilder.editorFrame(
                frame, filter: filter, crop: clip.crop,
                fitToFrame: clip.fitToFrame, backgroundColor: clip.backgroundColor,
                size: CGSize(width: width, height: width * 16 / 9), context: context
            )
        }
        return images
    }
}

struct ClipLooks: View {
    @Binding var clip: ClipEdit
    let mediaRoot: URL
    let sourceTime: Int
    @State private var thumbnails: [VideoFilter: CGImage] = [:]
    @State private var displayedSource: EditorFrameSource?

    private struct Request: Hashable {
        let source: EditorFrameSource
        let crop: NormalizedCrop
        let fitToFrame: Bool?
        let backgroundColor: TransitionAccentColor?
        let time: Int
    }

    var body: some View {
        let source = EditorFrameSource(file: clip.source, root: mediaRoot)
        ScrollView(.horizontal) {
            HStack(spacing: 10) {
                ForEach(VideoFilter.allCases, id: \.self) { filter in
                    let selected = clip.filter == filter
                    Button { clip.filter = filter } label: {
                        VStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 8)
                                .fill(FiveQColor.divider)
                                .frame(width: 52, height: 37)
                                .overlay {
                                    if displayedSource == source, let image = thumbnails[filter] {
                                        Image(decorative: image, scale: 1).resizable().scaledToFill()
                                    }
                                }
                                .clipShape(.rect(cornerRadius: 8))
                                .overlay {
                                    if selected {
                                        RoundedRectangle(cornerRadius: 8).strokeBorder(FiveQColor.action, lineWidth: 2)
                                    }
                                }
                            Text(filter == .monochrome ? "Mono" : filter.rawValue.capitalized)
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(selected ? FiveQColor.action : FiveQColor.ink)
                    }
                    .accessibilityIdentifier("creator.filter.\(filter.rawValue)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 12)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollIndicators(.hidden)
        .task(id: Request(source: source, crop: clip.crop, fitToFrame: clip.fitToFrame,
                          backgroundColor: clip.backgroundColor, time: sourceTime)) {
            // Coalesce continuous scrubs without refreshing on filter selection.
            if displayedSource == source { try? await Task.sleep(for: .milliseconds(80)) }
            guard !Task.isCancelled else { return }
            let results = await EditorFrames.images(
                clip: clip, root: mediaRoot, at: sourceTime, filters: VideoFilter.allCases, width: 144
            )
            guard !Task.isCancelled else { return }
            thumbnails = results
            displayedSource = source
        }
    }
}

struct CropChoices: View {
    @Binding var clip: ClipEdit

    private var background: Binding<Color> {
        Binding(get: { (clip.backgroundColor ?? .black).color },
                set: { clip.backgroundColor = TransitionAccentColor($0) })
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                choice(.fullFrame, "Fill", "rectangle.portrait")
                choice(.fullFrame, "Fit", "arrow.down.right.and.arrow.up.left", fit: true)
                choice(.centeredFourByFive, "4:5", "rectangle.portrait.inset.filled")
                choice(.centeredSquare, "Square", "square")
            }
            if clip.fitToFrame == true || clip.crop != .fullFrame {
                HStack(spacing: 8) {
                    Text("Background")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(FiveQColor.secondary)
                    ScrollView(.horizontal) {
                        HStack(spacing: 0) {
                            EditorColorOptions(background, selected: clip.backgroundColor ?? .black,
                                               label: "Video background", id: "creator.crop.color", includeNeutrals: true)
                        }
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                }
                .padding(.horizontal, 12)
            }
        }
        .padding(.vertical, 6)
    }

    private func choice(_ value: NormalizedCrop, _ name: String, _ symbol: String, fit: Bool = false) -> some View {
        let selected = (clip.fitToFrame == true) == fit && clip.crop == value
        return Button {
            var updated = clip
            updated.crop = value
            updated.fitToFrame = fit ? true : nil
            clip = updated
        } label: {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.title3)
                Text(name).font(.caption.weight(.medium))
            }
            .frame(minWidth: 52, maxWidth: 76, minHeight: 52)
            .foregroundStyle(selected ? FiveQColor.action : FiveQColor.ink)
            .background(selected ? FiveQColor.wash : .clear, in: .rect(cornerRadius: 10))
            .contentShape(.rect)
        }
        .accessibilityIdentifier("creator.crop.\(name)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension ClipEdit {
    func trimmed(start: Int, end: Int, maximum: Int, movingStart: Bool) -> ClipEdit {
        if movingStart {
            var result = self
            let lower = max(0, trimEndMilliseconds - maximum)
            let upper = max(lower, trimEndMilliseconds - 100)
            result.trimStartMilliseconds = min(upper, max(lower, start))
            return result
        }
        // Older drafts only know their current end. Keep that known extent
        // when shortening so the next drag can reveal the original frames.
        let sourceEnd = max(trimEndMilliseconds, sourceDurationMilliseconds ?? 0)
        let upper = min(trimStartMilliseconds + maximum, sourceEnd)
        let newEnd = min(upper, max(trimStartMilliseconds + 100, end))
        guard newEnd != trimEndMilliseconds else { return self }
        return ClipEdit(
            source: source, trimStartMilliseconds: trimStartMilliseconds, trimEndMilliseconds: newEnd,
            sourceDurationMilliseconds: sourceEnd, filter: filter, crop: crop,
            fitToFrame: fitToFrame, backgroundColor: backgroundColor
        )
    }
}

struct TrimHandleLayout {
    static let grip: CGFloat = 18
    static let target: CGFloat = 44
    let left: CGFloat
    let right: CGFloat

    // Move the hit areas outward when the selection is too narrow for two
    // centered targets. Both grips stay independently draggable.
    func hitRange(start: Bool) -> Range<CGFloat> {
        let inner = min((Self.target - Self.grip) / 2, max(0, right - left) / 2)
        if start {
            let end = left + Self.grip + inner
            return (end - Self.target) ..< end
        }
        let begin = right + Self.grip - inner
        return begin ..< (begin + Self.target)
    }
}

struct ClipTrimControl: View {
    let clip: ClipEdit
    let maximum: Int
    let mediaRoot: URL
    let sample: (Int?) -> Void
    let commit: (ClipEdit, Bool) -> Void
    @GestureState private var draft: ClipEdit? = nil

    private var source: ClipEdit {
        var source = clip
        source.trimStartMilliseconds = 0
        source.trimEndMilliseconds = max(clip.trimEndMilliseconds, clip.sourceDurationMilliseconds ?? 0)
        return source
    }

    var body: some View {
        GeometryReader { proxy in
            let grip = TrimHandleLayout.grip
            let width = max(1, proxy.size.width - 2 * grip)
            let scale = width / CGFloat(max(1, source.durationMilliseconds))
            let current = draft ?? clip
            let left = CGFloat(current.trimStartMilliseconds) * scale
            let right = CGFloat(current.trimEndMilliseconds) * scale
            let layout = TrimHandleLayout(left: left, right: right)
            ZStack(alignment: .leading) {
                ClipFilmstrip(clip: source, mediaRoot: mediaRoot)
                    .frame(width: width, height: 44)
                    .clipShape(.rect(cornerRadius: 5))
                    .offset(x: grip)
                Rectangle().fill(.black.opacity(0.68)).frame(width: left, height: 44).offset(x: grip)
                Rectangle().fill(.black.opacity(0.68)).frame(width: max(0, width - right), height: 44)
                    .offset(x: right + grip)
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(FiveQColor.action, lineWidth: 2)
                    .frame(width: right - left + 2 * grip, height: 50)
                    .offset(x: left)
                handle(start: true, scale: scale, layout: layout)
                handle(start: false, scale: scale, layout: layout)
            }
            .frame(width: proxy.size.width, height: 60, alignment: .leading)
        }
        .frame(height: 60)
        .padding(.horizontal, TrimHandleLayout.target - TrimHandleLayout.grip)
        .environment(\.layoutDirection, .leftToRight)
        .onChange(of: draft) { _, current in
            if current == nil { sample(nil) }
        }
        .onDisappear { sample(nil) }
    }

    private func handle(start: Bool, scale: CGFloat, layout: TrimHandleLayout) -> some View {
        let edgeTime = start ? clip.trimStartMilliseconds : clip.trimEndMilliseconds
        let origin = layout.hitRange(start: start).lowerBound
        let visibleLeft = start ? layout.left : layout.right + TrimHandleLayout.grip
        func edit(_ drag: DragGesture.Value) -> ClipEdit {
            let position = edgeTime + Int((drag.translation.width / scale).rounded())
            return clip.trimmed(start: position, end: position, maximum: maximum, movingStart: start)
        }
        return RoundedRectangle(cornerRadius: 6)
            .fill(FiveQColor.action)
            .frame(width: TrimHandleLayout.grip, height: 50)
            .overlay { Capsule().fill(FiveQColor.onAction).frame(width: 3, height: 19) }
            .offset(x: visibleLeft - origin)
            .frame(width: TrimHandleLayout.target, height: 58, alignment: .leading)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($draft) { drag, value, _ in value = edit(drag) }
                .onChanged { drag in
                    let value = edit(drag)
                    sample(start ? value.trimStartMilliseconds : max(0, value.trimEndMilliseconds - 34))
                }
                .onEnded { drag in
                    commit(edit(drag), start)
                    sample(nil)
                })
            .accessibilityElement()
            .accessibilityIdentifier(start ? "creator.trim.start" : "creator.trim.end")
            .accessibilityLabel(start ? "Trim start" : "Trim end")
            .accessibilityValue("\(Double(edgeTime) / 1_000, format: .number.precision(.fractionLength(1))) seconds")
            .accessibilityAdjustableAction { direction in
                let newTime = edgeTime + (direction == .increment ? 100 : -100)
                commit(clip.trimmed(start: newTime, end: newTime, maximum: maximum, movingStart: start), start)
            }
            .offset(x: origin)
    }
}

extension EditChapter {
    func applyingTrim(_ edit: ClipEdit) -> EditChapter {
        var updated = self
        let sourceCover = (clip?.trimStartMilliseconds ?? 0) + coverFrameMilliseconds
        updated.clip = edit
        updated.coverFrameMilliseconds = min(max(0, sourceCover - edit.trimStartMilliseconds),
                                             max(0, edit.durationMilliseconds - 1))
        return updated
    }
}
