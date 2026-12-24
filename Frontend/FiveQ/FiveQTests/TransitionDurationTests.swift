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
        var third = chapter(.colorDip, duration: 100)
        third.clip?.trimEndMilliseconds = 545
        var fourth = chapter(.colorDip, duration: 800)
        fourth.clip?.trimEndMilliseconds = 555
        fourth.titleEntrance = .still
        let recipe = EditRecipe(chapters: [
            chapter(.crossfade, duration: 1_200), second, third, fourth
        ])
        let preview = try await builder.build(recipe: recipe)
        XCTAssertEqual(preview.timeline.chapters, recipe.timeline())
        XCTAssertEqual(preview.timeline.durationMilliseconds, 16_200)
        let destination = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: destination) }
        let result = try await MediaExporter().export(preview, to: destination)
        XCTAssertEqual(Double(result.technical.durationMilliseconds), 16_200, accuracy: 35)

        let live = AVAssetImageGenerator(asset: preview.composition)
        live.videoComposition = preview.videoComposition
        for generator in [live, AVAssetImageGenerator(asset: AVURLAsset(url: destination))] {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            // Sample the top black bar of the square crop to isolate the card
            // from the moving water, and the center band for the question text.
            func sampleFrame(at milliseconds: Int64) async throws -> (red: Int, green: Int, darkest: Int) {
                let (frame, _) = try await generator.image(at: CMTime(value: milliseconds, timescale: 1_000))
                let context = try XCTUnwrap(CGContext(
                    data: nil, width: 216, height: 384, bitsPerComponent: 8, bytesPerRow: 216 * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                context.draw(frame, in: CGRect(x: 0, y: 0, width: 216, height: 384))
                let rgba = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
                let bar = (24 * 216 + 40) * 4
                let darkest = stride(from: 176 * 216 * 4, to: 208 * 216 * 4, by: 4)
                    .reduce(255) { min($0, Int(rgba[$1])) }
                return (Int(rgba[bar]), Int(rgba[bar + 1]), darkest)
            }
            let slideEnd = try await sampleFrame(at: 2_400)
            XCTAssertGreaterThan(slideEnd.red, 220)
            let blend = try await sampleFrame(at: 3_600) // Halfway from black to the light card.
            XCTAssertTrue((50 ... 225).contains(blend.red))

            // Text fades into a solid card. The full card then fades out to the
            // answer's held first frame in the last 300 ms of the title.
            let blank = try await sampleFrame(at: 4_200)
            let appearing = try await sampleFrame(at: 4_367)
            let settled = try await sampleFrame(at: 6_400)
            XCTAssertGreaterThan(blank.darkest, 215)
            XCTAssertGreaterThan(blank.darkest, appearing.darkest + 20)
            XCTAssertGreaterThan(appearing.darkest, settled.darkest + 20)
            XCTAssertGreaterThan(settled.red, 220)
            let leaving = try await sampleFrame(at: 6_500)
            let almostGone = try await sampleFrame(at: 6_600)
            let answer = try await sampleFrame(at: 6_800)
            XCTAssertGreaterThan(settled.red, leaving.red + 15)
            XCTAssertGreaterThan(leaving.red, almostGone.red + 20)
            XCTAssertGreaterThan(almostGone.red, answer.red + 20)
            XCTAssertLessThan(answer.red, 30)

            let enteringDip = try await sampleFrame(at: 7_700)
            XCTAssertTrue((50 ... 225).contains(enteringDip.green))
            XCTAssertLessThan(enteringDip.red, 40)
            let dip = try await sampleFrame(at: 8_200)
            XCTAssertLessThan(dip.red, 40)
            XCTAssertGreaterThan(dip.green, 220)
            let reveal = try await sampleFrame(at: 8_700) // Incoming light card underneath green.
            XCTAssertTrue((50 ... 225).contains(reveal.red))
            XCTAssertGreaterThan(reveal.green, 220)

            // The 100 ms dip starts at 12,245 ms. Its midpoint falls between frames.
            let shortIn = try await sampleFrame(at: 12_267)
            let shortPeak = try await sampleFrame(at: 12_300)
            let shortOut = try await sampleFrame(at: 12_334)
            XCTAssertTrue((50 ... 225).contains(shortIn.green))
            XCTAssertLessThan(shortIn.red, 40)
            XCTAssertLessThan(shortPeak.red, 30)
            XCTAssertGreaterThan(shortPeak.green, 230)
            XCTAssertTrue((50 ... 235).contains(shortOut.red))
            XCTAssertGreaterThan(shortOut.green, 220)
            let stillEnd = try await sampleFrame(at: 14_800)
            XCTAssertGreaterThan(stillEnd.red, 220)
            let ending = try await sampleFrame(at: 15_800) // Final fade is still in progress.
            XCTAssertTrue((50 ... 225).contains(ending.green))
            let final = try await sampleFrame(at: 16_100)
            XCTAssertLessThan(final.red, 40)
            XCTAssertGreaterThan(final.green, 220)
        }
    }
}
