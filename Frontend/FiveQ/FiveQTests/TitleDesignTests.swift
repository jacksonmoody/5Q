@preconcurrency import AVFoundation
import FiveQDomain
@testable import FiveQMedia
import Foundation
import Testing

private func designChapter(question: String = "Sunset?", handle: String = "alex") -> EditChapter {
    EditChapter(
        questionID: UUID(), questionText: question,
        asker: ProfileSummary(id: UUID(), handle: handle, displayName: "Alex"),
        titleCardDurationMilliseconds: 2_700, theme: .accent,
        transition: .colorDip, transitionAccentColor: .init(red: 255, green: 225, blue: 210)
    )
}

@Test("Drafts remember each card's design independently of transition color and publish timing")
func titleDesignDraftRoundTrip() throws {
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    let legacy = try encoder.encode(designChapter())
    let oldKeys = try #require(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
    let designKeys = ["titleColor", "titleFont", "titleAlignment", "titleEntrance"]
    #expect(designKeys.allSatisfy { oldKeys[$0] == nil })
    let original = try decoder.decode(EditChapter.self, from: legacy)
    #expect(original.resolvedTitleColor == original.transitionAccentColor)

    var custom = original
    custom.titleColor = .black
    custom.titleFont = .mono
    custom.titleAlignment = .leading
    custom.titleEntrance = .slide
    let data = try encoder.encode(EditRecipe(chapters: [custom, designChapter()]))
    let loaded = try decoder.decode(EditRecipe.self, from: data)
    #expect(loaded.chapters[0] == custom)
    #expect(loaded.chapters[1].titleColor == nil)
    let manifest = PublishChapterManifest(position: 1, chapter: custom)
    #expect(manifest == PublishChapterManifest(position: 1, chapter: original))
    #expect(manifest.transitionDurationMilliseconds == 300)
    let fields = try #require(JSONSerialization.jsonObject(with: encoder.encode(manifest)) as? [String: Any])
    #expect(designKeys.allSatisfy { fields[$0] == nil })
}

// Sample at one fifth of the export resolution. Greyscale lets these checks
// tolerate differences in display profiles and video encoders.
private func luminance(_ image: CGImage) throws -> [UInt8] {
    let context = try #require(CGContext(
        data: nil, width: 216, height: 384, bitsPerComponent: 8, bytesPerRow: 216,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
    ))
    context.draw(image, in: CGRect(x: 0, y: 0, width: 216, height: 384))
    let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    return Array(UnsafeBufferPointer(start: bytes, count: 216 * 384))
}

private func cardPixels(_ chapter: EditChapter) throws -> [UInt8] {
    let image = try MediaCompositionBuilder.titleCardPreview(chapter: chapter, position: 1, count: 2)
    #expect(image.width == 1_080 && image.height == 1_920)
    return try luminance(image)
}

@Test("Title previews render each font, alignment and background inside both phone crops")
func titleDesignPreview() throws {
    var chapter = designChapter()
    let legacy = try cardPixels(chapter)
    #expect(legacy[0] > 190)
    chapter.titleColor = .black
    let defaultCard = try cardPixels(chapter)
    chapter.titleAlignment = .center
    let centered = try cardPixels(chapter)
    #expect(centered[0] < 10)
    chapter.titleAlignment = .leading
    let leading = try cardPixels(chapter)
    #expect(defaultCard == leading)
    let firstTextColumn = { (pixels: [UInt8]) in
        (0 ..< 216).first { x in (170 ..< 214).contains { y in pixels[y * 216 + x] > 130 } }
    }
    let leftEdge = try #require(firstTextColumn(leading))
    let middleEdge = try #require(firstTextColumn(centered))
    #expect(leftEdge + 20 < middleEdge)

    var longCard = designChapter(
        question: String(repeating: "W", count: FiveQLimits.maximumQuestionLength),
        handle: String(repeating: "W", count: 30)
    )
    longCard.titleColor = .black
    var renderings = Set<[UInt8]>()
    for font in TitleCardFont.allCases {
        longCard.titleFont = font
        let pixels = try cardPixels(longCard)
        renderings.insert(pixels)
        // Unfolded 706:1003 aspect fill keeps the central 152 rows. A tall
        // phone instead loses some of the sides of the portrait canvas.
        let text = pixels.indices.filter { pixels[$0] > 120 }
        #expect(text.count > 100)
        #expect(text.allSatisfy { (116 ..< 268).contains($0 / 216) && (24 ..< 192).contains($0 % 216) })
        let handle = text.filter { (31 ... 43).contains(abs($0 / 216 - 192)) }
        let occupiedRows = Set(handle.map { $0 / 216 })
        #expect(!occupiedRows.isEmpty && occupiedRows.count <= 7)
    }
    #expect(renderings.count == TitleCardFont.allCases.count)
}

@Test("Questions and handles retain contrast on both themes and near the accent color threshold")
func titleDesignContrast() throws {
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    func relativeLuminance(_ color: CGColor) throws -> Double {
        let rgb = try #require(color.converted(to: space, intent: .defaultIntent, options: nil)?.components)
        let linear = rgb.map { component in
            let c = Double(component)
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }
    for theme in TitleCardTheme.allCases {
        for gray: UInt8 in [117, 118] {
            let palette = TitlePalette(theme: theme, accentColor: .init(red: gray, green: gray, blue: gray))
            let background = try relativeLuminance(palette.background)
            for color in [palette.primaryText, palette.secondaryText] {
                let foreground = try relativeLuminance(color)
                let ratio = (max(background, foreground) + 0.05) / (min(background, foreground) + 0.05)
                #expect(ratio >= 4.5)
            }
        }
    }
}

private final class TitleFixture {}

@Test("Preview and MP4 gradually reveal each title line in order, fade them out together and preserve Slide")
func titleDesignExport() async throws {
    let source = try #require(Bundle(for: TitleFixture.self).url(forResource: "FiveQSample", withExtension: "mp4"))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let imported = try await LocalVideoImporter(mediaRoot: root).importVideo(from: source)
    let chapters = [TitleCardEntrance.fade, .slide].map { entrance in
        var chapter = designChapter(question: entrance == .fade ? "Where would you spend a day off?" : "Sunset?")
        chapter.clip = ClipEdit(source: imported.reference, trimEndMilliseconds: 1_000)
        chapter.titleColor = .black
        chapter.titleEntrance = entrance
        if entrance == .slide { chapter.transition = .cut }
        return chapter
    }
    let recipe = EditRecipe(chapters: chapters)
    let builder = MediaCompositionBuilder(mediaResolver: RootedLocalMediaResolver(rootDirectory: root))
    let built = try await builder.build(recipe: recipe)
    let result = try await MediaExporter().export(built, to: root.appendingPathComponent("title.mp4"))
    let preview = AVAssetImageGenerator(asset: built.composition)
    preview.videoComposition = built.videoComposition
    let timeline = recipe.timeline()
    for generator in [preview, AVAssetImageGenerator(asset: AVURLAsset(url: result.fileURL))] {
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        func pixels(frame: Int64, relativeTo milliseconds: Int = 0) async throws -> [UInt8] {
            let start = CMTime(value: Int64(milliseconds), timescale: 1_000)
            let (image, _) = try await generator.image(at: start + CMTime(value: frame, timescale: 30))
            return try luminance(image)
        }

        // Sample all four overlapping fades in one forward pass at 100 ms intervals.
        var frames = [[UInt8]]()
        for tick in 0 ... 12 {
            frames.append(try await pixels(frame: Int64(tick * 3)))
        }

        // The number, handle and two lines of the question occupy separate
        // bands. Use settled letter edges to measure contrast against nearby
        // background, even when the video is visible behind the fading text.
        let settled = try await pixels(frame: 45)
        let edges = [130 ..< 149, 149 ..< 164, 164 ..< 192, 192 ..< 220].map { rows in
            (rows.lowerBound * 216 ..< rows.upperBound * 216).filter { i in
                settled[i] > 120 && settled[i - 3] < 25
            }
        }
        try #require(edges.allSatisfy { $0.count > 10 })
        func contrast(_ image: [UInt8]) -> [Double] {
            edges.map { line in
                func ink(_ pixels: [UInt8]) -> Double {
                    line.reduce(0.0) { $0 + Double(pixels[$1]) - Double(pixels[$1 - 3]) }
                }
                return ink(image) / ink(settled)
            }
        }
        let levels = frames.map(contrast)
        for line in edges.indices {
            let start = line * 2 // Each 600 ms fade starts 200 ms after the previous one.
            let ink = levels.map { $0[line] }
            let fade = Array(ink[start ... start + 6])
            #expect(ink.prefix(start + 1).allSatisfy { abs($0) < 0.09 })
            #expect(ink.dropFirst(start + 6).allSatisfy { $0 > 0.9 })

            // Allow easing and compression, but require distinct intermediate
            // levels and reject abrupt jumps anywhere, including the first frame.
            #expect(fade[2] > 0.10 && fade[4] < 0.95)
            #expect(fade[3] > fade[2] + 0.05 && fade[4] > fade[3] + 0.05)
            let changes = zip(fade, fade.dropFirst()).map { $0.1 - $0.0 }
            #expect(changes.allSatisfy { (-0.05 ... 0.4).contains($0) }, "Line \(line + 1) had contrast values \(fade)")
        }
        let end = timeline[0].titleRange.end
        let fading = contrast(try await pixels(frame: -5, relativeTo: end))
        let gone = contrast(try await pixels(frame: 0, relativeTo: end))
        #expect(fading.allSatisfy { $0 > 0.12 && $0 < 0.90 })
        #expect(gone.allSatisfy { abs($0) < 0.15 })

        let start = timeline[1].titleRange.start
        let first = try await pixels(frame: 0, relativeTo: start)
        let middle = try await pixels(frame: 2, relativeTo: start)
        let last = try await pixels(frame: 15, relativeTo: start)
        let firstPeak = try #require(first.max())
        let middlePeak = try #require(middle.max())
        #expect(firstPeak < 50)
        #expect(middlePeak > 30 && middlePeak < 210)
        #expect(last[0] < 20)
        #expect(last.filter { $0 > 190 }.count > 40)

        // Slide still moves the question vertically as it appears.
        func questionCenter(_ pixels: [UInt8]) throws -> Double {
            let rows = (174 ..< 211).filter { y in
                (0 ..< 216).contains { x in pixels[y * 216 + x] > 30 }
            }
            let top = try #require(rows.first)
            let bottom = try #require(rows.last)
            return Double(top + bottom) / 2
        }
        let movement = try abs(questionCenter(middle) - questionCenter(last))
        #expect(movement > 2)
    }
}
