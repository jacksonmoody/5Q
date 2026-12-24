@preconcurrency import AVFoundation
import CoreImage
import FiveQDomain
import FiveQMedia
import XCTest

nonisolated final class VideoOrientationTests: XCTestCase {
    func testRotatedAnswerMatchesEditorFrame() async throws {
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "FiveQSample", withExtension: "mp4"))
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: file) }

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

        let clip = ClipEdit(source: LocalMediaReference(relativePath: file.lastPathComponent),
                            trimEndMilliseconds: 1_000, filter: .vivid)
        let chapter = EditChapter(questionID: UUID(), questionText: "Where was this?",
                                  asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"), clip: clip)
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
        let error = zip(rendered, reference).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        let inverted = zip(rendered, reference.reversed()).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        XCTAssertLessThan(error, inverted / 2, "The composed answer must match the orientation shown while editing")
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
