@preconcurrency import AVFoundation
import FiveQDomain
import FiveQMedia
import XCTest

nonisolated final class TransitionDurationTests: XCTestCase {
    private func chapter(_ transition: ChapterTransition, duration: Int? = nil) -> EditChapter {
        EditChapter(
            questionID: UUID(), questionText: "Where is this?",
            asker: ProfileSummary(id: UUID(), handle: "maya", displayName: "Maya"),
            clip: ClipEdit(source: LocalMediaReference(relativePath: "FiveQSample.mp4"),
                           trimEndMilliseconds: 500, crop: .centeredSquare),
            titleCardDurationMilliseconds: 2_500, theme: .light, titleEntrance: .slide,
            transition: transition, transitionDurationMilliseconds: duration,
            transitionAccentColor: .init(red: 0, green: 255, blue: 0)
        )
    }

    func testSavedDurationAndManifest() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let legacy = try encoder.encode(chapter(.crossfade))
        var answer = try decoder.decode(EditChapter.self, from: legacy)
        XCTAssertEqual(answer.transitionDurationMilliseconds, 300)
        answer.transitionDurationMilliseconds = 1_200
        answer.transition = .colorDip
        let recipe = EditRecipe(chapters: [answer])
        let reopened = try decoder.decode(EditRecipe.self, from: encoder.encode(recipe))
        XCTAssertEqual(reopened, recipe)
        let manifest = PublishChapterManifest(position: 1, chapter: reopened.chapters[0])
        let json = try JSONSerialization.jsonObject(with: encoder.encode(manifest)) as? [String: Any]
        XCTAssertEqual(json?["transitionDurationMs"] as? Int, 1_200)
        XCTAssertEqual(json?["totalDurationMs"] as? Int, 4_200)
        answer.transition = .cut
        XCTAssertEqual(answer.transitionDurationMilliseconds, 0)
        XCTAssertEqual(answer.totalDurationMilliseconds, 3_000)
        answer.transition = .crossfade
        XCTAssertEqual(answer.transitionDurationMilliseconds, 300)
    }

    func testDurationStepsAndChapterLimit() throws {
        for duration in [0, 50, 150, 2_100] {
            let answer = chapter(.crossfade, duration: duration)
            let recipe = EditRecipe(chapters: [answer])
            XCTAssertEqual(recipe.validationErrors(), [.invalidTransitionDuration(answer.id)])
            XCTAssertThrowsError(try MediaTimelineBuilder.build(for: recipe)) { error in
                XCTAssertEqual(error as? MediaTimelineValidationError, .invalidTransitionDuration(answer.id))
            }
        }
        var answer = chapter(.colorDip, duration: 100)
        answer.clip?.trimEndMilliseconds = 57_400
        let valid = EditRecipe(chapters: [answer])
        XCTAssertTrue(valid.validationErrors().isEmpty)
        XCTAssertEqual(try MediaTimelineBuilder.build(for: valid).durationMilliseconds, 60_000)
        answer.transitionDurationMilliseconds += 100
        let tooLong = EditRecipe(chapters: [answer])
        XCTAssertEqual(tooLong.validationErrors(), [.chapterTooLong(answer.id)])
        XCTAssertThrowsError(try MediaTimelineBuilder.build(for: tooLong))
    }

    func testCustomTransitionsInPreviewAndExport() async throws {
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "FiveQSample", withExtension: "mp4"))
        let builder = MediaCompositionBuilder(
            mediaResolver: RootedLocalMediaResolver(rootDirectory: sample.deletingLastPathComponent())
        )
        var second = chapter(.colorDip, duration: 2_000)
        second.titleEntrance = .fade
        let recipe = EditRecipe(chapters: [
            chapter(.crossfade, duration: 1_200), second, chapter(.colorDip, duration: 800)
        ])
        let preview = try await builder.build(recipe: recipe)
        XCTAssertEqual(preview.timeline.chapters, recipe.timeline())
        XCTAssertEqual(preview.timeline.durationMilliseconds, 13_000)
        let destination = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: destination) }
        let result = try await MediaExporter().export(preview, to: destination)
        XCTAssertEqual(Double(result.technical.durationMilliseconds), 13_000, accuracy: 35)

        let live = AVAssetImageGenerator(asset: preview.composition)
        live.videoComposition = preview.videoComposition
        for generator in [live, AVAssetImageGenerator(asset: AVURLAsset(url: destination))] {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            // The square crop leaves black bars. Sample one to isolate the transition
            // from the moving water, independent of text and the incoming entrance.
            func pixel(at milliseconds: Int64) async throws -> (red: Int, green: Int) {
                let (frame, _) = try await generator.image(at: CMTime(value: milliseconds, timescale: 1_000))
                let context = try XCTUnwrap(CGContext(
                    data: nil, width: 54, height: 96, bitsPerComponent: 8, bytesPerRow: 54 * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                context.draw(frame, in: CGRect(x: 0, y: 0, width: 54, height: 96))
                let rgba = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self).advanced(by: (6 * 54 + 10) * 4)
                return (Int(rgba[0]), Int(rgba[1]))
            }
            let blend = try await pixel(at: 3_600)       // Halfway from black to the light card.
            XCTAssertTrue((50 ... 225).contains(blend.red))
            let dip = try await pixel(at: 8_200)         // Midpoint of the full two-second dip.
            XCTAssertLessThan(dip.red, 40)
            XCTAssertGreaterThan(dip.green, 220)
            let reveal = try await pixel(at: 8_700)      // Incoming light card underneath green.
            XCTAssertTrue((50 ... 225).contains(reveal.red))
            XCTAssertGreaterThan(reveal.green, 220)
            let ending = try await pixel(at: 12_600)     // Final fade is still in progress.
            XCTAssertTrue((50 ... 225).contains(ending.green))
            let final = try await pixel(at: 12_900)
            XCTAssertLessThan(final.red, 40)
            XCTAssertGreaterThan(final.green, 220)
        }
    }
}
