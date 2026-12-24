@preconcurrency import AVFoundation
import CoreImage
import FiveQDomain
import FiveQMedia
import XCTest
@testable import FiveQ

nonisolated final class VideoOrientationTests: XCTestCase {
    private static func rotateSample(to file: URL) async throws {
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "FiveQSample", withExtension: "mp4"))

        // Keep the original pixels and audio. Only the track matrix rotates the picture.
        let source = AVURLAsset(url: sample)
        let rotated = AVMutableComposition()
        for type in [AVMediaType.video, .audio] {
            let tracks = try await source.loadTracks(withMediaType: type)
            let input = try XCTUnwrap(tracks.first)
            let output = try XCTUnwrap(rotated.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid))
            try output.insertTimeRange(try await input.load(.timeRange), of: input, at: .zero)
            if type == .video {
                let size = try await input.load(.naturalSize)
                output.preferredTransform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: size.height, ty: 0)
            }
        }
        let export = try XCTUnwrap(AVAssetExportSession(asset: rotated, presetName: AVAssetExportPresetPassthrough))
        try await export.export(to: file, as: .mov)
    }

    private func chapter(_ clip: ClipEdit? = nil) -> EditChapter {
        EditChapter(questionID: UUID(), questionText: "Where was this?",
                    asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"), clip: clip)
    }

    @MainActor
    func testLandscapeImportAndTrimPreserveOriginalAndSavedFraming() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: file) }
        try await Self.rotateSample(to: file)
        let bytes = try Data(contentsOf: file)
        let dependencies = try AppDependencies.mock()
        let model = CreatorModel(draftID: nil, dependencies: dependencies)
        let answer = chapter()
        model.recipe.chapters = [answer]
        try await model.importVideo(from: file, chapterID: answer.id)
        var clip = try XCTUnwrap(model.recipe.chapters.first?.clip)
        let imported = dependencies.persistence.mediaRoot.appending(path: clip.source.relativePath)
        defer { try? FileManager.default.removeItem(at: imported) }
        XCTAssertEqual(clip.fitToFrame, true, "Use the display orientation when importing a rotated movie")
        clip.backgroundColor = .init(red: 18, green: 212, blue: 41)
        let shorter = clip.trimmed(start: 0, end: 1_000, maximum: 60_000, movingStart: false)
        XCTAssertTrue(model.saveEdits([answer.applyingTrim(shorter)]))
        let draft = try XCTUnwrap(try dependencies.persistence.recipe(id: model.recipe.id))
        let saved = try XCTUnwrap(draft.chapters.first?.clip)
        XCTAssertEqual(saved.trimEndMilliseconds, 1_000)
        XCTAssertEqual(saved.trimmed(start: 0, end: clip.trimEndMilliseconds, maximum: 60_000, movingStart: false), clip)
        XCTAssertEqual(try Data(contentsOf: imported), bytes)
    }

    func testRotatedAnswerMatchesEditorFrame() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: file) }
        try await Self.rotateSample(to: file)

        // A draft saved before Fit existed must still fill the portrait canvas.
        let legacy = """
        {"source":{"relativePath":"\(file.lastPathComponent)"},"trimStartMilliseconds":0,"trimEndMilliseconds":1000,
         "filter":"vivid","crop":{"x":0,"y":0,"width":1,"height":1}}
        """
        let clip = try JSONDecoder().decode(ClipEdit.self, from: Data(legacy.utf8))
        XCTAssertNil(clip.fitToFrame)
        XCTAssertNil(clip.backgroundColor)
        let chapter = self.chapter(clip)
        let builder = MediaCompositionBuilder(
            mediaResolver: RootedLocalMediaResolver(rootDirectory: file.deletingLastPathComponent())
        )
        let built = try await builder.build(recipe: EditRecipe(chapters: [chapter]))
        let offset = CMTime(value: 1, timescale: 2)
        let editor = AVAssetImageGenerator(asset: AVURLAsset(url: file))
        editor.appliesPreferredTrackTransform = true
        let preview = AVAssetImageGenerator(asset: built.composition)
        preview.videoComposition = built.videoComposition
        for generator in [editor, preview] {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
        }
        let (oriented, _) = try await editor.image(at: offset)
        XCTAssertGreaterThan(oriented.width, oriented.height, "The fixture lost its quarter-turn")
        let start = CMTime(value: Int64(chapter.titleCardDurationMilliseconds), timescale: 1_000)
        let (actual, _) = try await preview.image(at: start + offset)
        let expected = try XCTUnwrap(MediaCompositionBuilder.editorFrame(
            oriented, filter: clip.filter, crop: clip.crop,
            size: CGSize(width: actual.width, height: actual.height), context: CIContext()
        ))

        // Compare the sky and sea spatially, allowing for differences in color conversion.
        let reference = try luminance(expected)
        let rendered = try luminance(actual)
        XCTAssertGreaterThan(rendered.prefix(36 * 8).max() ?? 0, 40)
        XCTAssertGreaterThan(rendered.suffix(36 * 8).max() ?? 0, 40)
        let error = zip(rendered, reference).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        let inverted = zip(rendered, reference.reversed()).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        XCTAssertLessThan(error, inverted / 2, "The composed answer must match the orientation shown while editing")
    }

    func testLandscapeFitAndCustomBackgroundInEditorPreviewAndExport() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).mov")
        let destination = file.deletingPathExtension().appendingPathExtension("mp4")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: destination)
        }
        try await Self.rotateSample(to: file)
        let color = TransitionAccentColor(red: 74, green: 186, blue: 88)
        let clip = ClipEdit(source: LocalMediaReference(relativePath: file.lastPathComponent),
                            trimEndMilliseconds: 1_000, fitToFrame: true, backgroundColor: color)
        let answer = chapter(clip)
        let builder = MediaCompositionBuilder(
            mediaResolver: RootedLocalMediaResolver(rootDirectory: file.deletingLastPathComponent())
        )
        let built = try await builder.build(recipe: EditRecipe(chapters: [answer]))
        _ = try await MediaExporter().export(built, to: destination)
        let preview = AVAssetImageGenerator(asset: built.composition)
        preview.videoComposition = built.videoComposition
        let exported = AVAssetImageGenerator(asset: AVURLAsset(url: destination))
        let original = AVAssetImageGenerator(asset: AVURLAsset(url: file))
        original.appliesPreferredTrackTransform = true
        for generator in [original, preview, exported] {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
        }
        let offset = CMTime(value: 1, timescale: 2)
        let (oriented, _) = try await original.image(at: offset)
        let editor = try XCTUnwrap(MediaCompositionBuilder.editorFrame(
            oriented, filter: clip.filter, crop: clip.crop, fitToFrame: clip.fitToFrame, backgroundColor: color,
            size: CGSize(width: 540, height: 960), context: CIContext()
        ))
        let time = CMTime(value: Int64(answer.titleCardDurationMilliseconds), timescale: 1_000) + offset
        let (live, _) = try await preview.image(at: time)
        let (movie, _) = try await exported.image(at: time)
        let reference = try luminance(oriented)
        for image in [editor, live, movie] {
            // Isolate the expected 16:9 strip independently of the app's scaling code.
            let width = CGFloat(image.width)
            let height = width * CGFloat(oriented.height) / CGFloat(oriented.width)
            let gap = (CGFloat(image.height) - height) / 2
            let strip = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: gap, width: width, height: height)))
            let error = zip(try luminance(strip), reference).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            XCTAssertLessThan(error / reference.count, 12, "Fit must preserve the complete oriented picture")

            let rgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try XCTUnwrap(CGContext(
                data: nil, width: 9, height: 16, bitsPerComponent: 8, bytesPerRow: 36,
                space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 9, height: 16))
            let rgba = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            for row in [2, 13] {
                let pixel = (row * 9 + 4) * 4
                for (channel, value) in [color.red, color.green, color.blue].enumerated() {
                    XCTAssertEqual(Int(rgba[pixel + channel]), Int(value), accuracy: 20)
                }
            }
        }
    }

    private func luminance(_ image: CGImage) throws -> [UInt8] {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 36, height: 64, bitsPerComponent: 8, bytesPerRow: 36,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 36, height: 64))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: pixels, count: 36 * 64))
    }
}
