@preconcurrency import AVFoundation
import FiveQDomain
import FiveQMedia
import UniformTypeIdentifiers
import XCTest

nonisolated final class TransitionDurationTests: XCTestCase {
    private func chapter(_ transition: ChapterTransition, duration: Int? = nil, question: String = "Where is this?") -> EditChapter {
        EditChapter(
            questionID: UUID(), questionText: question,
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

    func testTransitionStepsRemainValidForLongAnswers() throws {
        for duration in [0, 50, 150, 2_100] {
            let answer = chapter(.crossfade, duration: duration)
            let recipe = EditRecipe(chapters: [answer])
            XCTAssertEqual(recipe.validationErrors(), [.invalidTransitionDuration(answer.id)])
            XCTAssertThrowsError(try MediaTimelineBuilder.build(for: recipe)) { error in
                XCTAssertEqual(error as? MediaTimelineValidationError, .invalidTransitionDuration(answer.id))
            }
        }
        var answer = chapter(.colorDip, duration: 100)
        answer.clip?.trimEndMilliseconds = 595_400
        var recipe = EditRecipe(chapters: [answer])
        XCTAssertFalse(recipe.exceedsPublishDurationLimit)
        XCTAssertEqual(try MediaTimelineBuilder.build(for: recipe).durationMilliseconds, 600_000)
        recipe.chapters[0].transitionDurationMilliseconds += 100
        XCTAssertTrue(recipe.exceedsPublishDurationLimit)
        XCTAssertTrue(recipe.validationErrors().isEmpty)
        XCTAssertEqual(try MediaTimelineBuilder.build(for: recipe).durationMilliseconds, 600_100)
    }

    func testEndCardReservesTwoSecondsOncePerVideo() throws {
        var recipe = EditRecipe(chapters: (0 ..< 5).map { index in
            var item = chapter(.cut)
            item.clip?.trimEndMilliseconds = index == 4 ? 115_500 : 117_500
            return item
        })
        XCTAssertEqual(FiveQLimits.endCardDurationMilliseconds, 2_000)
        XCTAssertTrue(recipe.validationErrors().isEmpty)
        let timeline = try MediaTimelineBuilder.build(for: recipe)
        XCTAssertEqual(timeline.chapters, recipe.timeline())
        XCTAssertEqual(timeline.chapters.last?.transitionRange.end, 598_000)
        XCTAssertEqual(recipe.renderedDurationMilliseconds, 600_000)
        XCTAssertEqual(timeline.durationMilliseconds, recipe.renderedDurationMilliseconds)
        XCTAssertFalse(recipe.exceedsPublishDurationLimit)

        recipe.chapters[4].clip?.trimEndMilliseconds = 115_501
        XCTAssertTrue(recipe.exceedsPublishDurationLimit)
        XCTAssertTrue(recipe.validationErrors().isEmpty)
        XCTAssertEqual(try MediaTimelineBuilder.build(for: recipe).durationMilliseconds, 600_001)
        XCTAssertEqual(try MediaTimelineBuilder.build(for: recipe, includeEndCard: false).durationMilliseconds, 598_001)
    }

    func testPreviewCanSeekPastTenMinutesAndTrimBackToPublish() async throws {
        // A second copy at 10:00 keeps the fixture small and provides real
        // picture and audio past the publish boundary without a long encode.
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "FiveQSample", withExtension: "mp4"))
        let source = AVURLAsset(url: sample)
        let movie = AVMutableComposition()
        for type in [AVMediaType.video, .audio] {
            let tracks = try await source.loadTracks(withMediaType: type)
            let input = try XCTUnwrap(tracks.first)
            let output = try XCTUnwrap(movie.addMutableTrack(
                withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid
            ))
            let start = try await input.load(.timeRange).start
            let range = CMTimeRange(start: start, duration: CMTime(value: 5, timescale: 1))
            try output.insertTimeRange(range, of: input, at: .zero)
            try output.insertTimeRange(range, of: input, at: CMTime(value: 600, timescale: 1))
        }
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: file) }
        let writer = try XCTUnwrap(AVAssetExportSession(asset: movie, presetName: AVAssetExportPresetPassthrough))
        try await writer.export(to: file, as: .mov)

        let builder = MediaCompositionBuilder(
            mediaResolver: RootedLocalMediaResolver(rootDirectory: file.deletingLastPathComponent())
        )
        var item = chapter(.cut)
        item.clip = ClipEdit(source: LocalMediaReference(relativePath: file.lastPathComponent),
                             trimEndMilliseconds: 604_000, sourceDurationMilliseconds: 605_000)
        var recipe = EditRecipe(chapters: [item])
        XCTAssertTrue(recipe.exceedsPublishDurationLimit)
        let preview = try await builder.build(recipe: recipe)
        XCTAssertEqual(preview.timeline.durationMilliseconds, 608_500)
        let generator = AVAssetImageGenerator(asset: preview.composition)
        generator.videoComposition = preview.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let lateFrame = try await pixels(generator, at: 603_500)
        XCTAssertTrue(stride(from: 2, to: lateFrame.count, by: 4).contains { lateFrame[$0] > 60 })

        recipe.chapters[0].clip?.trimStartMilliseconds = 600_000
        XCTAssertFalse(recipe.exceedsPublishDurationLimit)
        let trimmed = try await builder.build(recipe: recipe)
        XCTAssertEqual(trimmed.timeline.durationMilliseconds, 8_500)
    }

    private func pixels(_ generator: AVAssetImageGenerator, at ms: Int64) async throws -> [UInt8] {
        let (frame, _) = try await generator.image(at: CMTime(value: ms, timescale: 1_000))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 216, height: 384, bitsPerComponent: 8, bytesPerRow: 216 * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(frame, in: CGRect(x: 0, y: 0, width: 216, height: 384))
        let rgba = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: rgba, count: 216 * 384 * 4))
    }

    func testEndCardAfterCutInPreviewAndExport() async throws {
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "FiveQSample", withExtension: "mp4"))
        let builder = MediaCompositionBuilder(
            mediaResolver: RootedLocalMediaResolver(rootDirectory: sample.deletingLastPathComponent())
        )
        let item = EditChapter(
            questionID: UUID(), questionText: "Where do you go to unwind?",
            asker: ProfileSummary(id: UUID(), handle: "maya", displayName: "Maya"),
            clip: ClipEdit(source: LocalMediaReference(relativePath: sample.lastPathComponent),
                           trimEndMilliseconds: 3_000),
            titleCardDurationMilliseconds: 2_500, titleEntrance: .fade, transition: .cut
        )
        let preview = try await builder.build(recipe: EditRecipe(chapters: [item]))
        XCTAssertEqual(preview.timeline.durationMilliseconds, 7_500)
        let destination = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: destination) }
        let result = try await MediaExporter().export(preview, to: destination)
        XCTAssertEqual(Double(result.technical.durationMilliseconds), 7_500, accuracy: 35)

        let live = AVAssetImageGenerator(asset: preview.composition)
        live.videoComposition = preview.videoComposition
        for generator in [live, AVAssetImageGenerator(asset: AVURLAsset(url: destination))] {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            // Compare frames within the same decoder to allow for video color conversion.
            func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
                let total = zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                return Double(total) / Double(a.count)
            }
            let answer = try await pixels(generator, at: 5_467)
            let start = try await pixels(generator, at: 5_500)
            let entering = try await pixels(generator, at: 5_700)
            let card = try await pixels(generator, at: 5_934)
            let held = try await pixels(generator, at: 7_067)
            let fading = try await pixels(generator, at: 7_300)
            let last = try await pixels(generator, at: 7_467)
            let span = difference(answer, card)
            XCTAssertGreaterThan(span, 15)
            XCTAssertLessThan(difference(answer, start), span * 0.2)
            XCTAssertTrue((0.2 ... 0.8).contains(difference(entering, card) / span))
            XCTAssertLessThan(difference(card, held), 4)

            // A solid blue field surrounds the white logo and URL. Both must
            // remain visible in the middle band when cropped on a wide phone.
            let bar = (24 * 216 + 40) * 4
            XCTAssertGreaterThan(Int(card[bar + 2]), Int(card[bar + 1]) + 25)
            XCTAssertGreaterThan(Int(card[bar + 1]), Int(card[bar]) + 25)
            let inkRows = (116 ..< 268).filter { y in
                (20 ..< 196).contains { x in
                    let offset = (y * 216 + x) * 4
                    return card[offset] > 205 && card[offset + 1] > 205 && card[offset + 2] > 205
                }
            }
            XCTAssertGreaterThan(inkRows.count, 20)
            XCTAssertTrue(zip(inkRows, inkRows.dropFirst()).contains { $0.1 - $0.0 > 2 })
            XCTAssertGreaterThan(Int(card[bar + 2]), Int(fading[bar + 2]) + 25)
            XCTAssertGreaterThan(Int(fading[bar + 2]), Int(last[bar + 2]) + 25)
            XCTAssertLessThan(last[bar + 2], 50)
        }

        let attachment = XCTAttachment(data: try Data(contentsOf: result.fileURL),
                                       uniformTypeIdentifier: UTType.mpeg4Movie.identifier)
        attachment.name = "5Q End Card.mp4"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testAutomaticCrossfadesInPreviewAndExport() async throws {
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "FiveQSample", withExtension: "mp4"))
        let builder = MediaCompositionBuilder(
            mediaResolver: RootedLocalMediaResolver(rootDirectory: sample.deletingLastPathComponent())
        )
        var first = chapter(.cut)
        first.clip?.trimEndMilliseconds = 1_500
        var second = chapter(.cut, question: "Sunrise or sunset?")
        second.titleEntrance = .fade
        second.clip?.trimEndMilliseconds = 1_500
        // An older draft reserves 300 ms at the end. It must dissolve to the
        // same blue mark, without showing the old green transition.
        var third = chapter(.colorDip, question: "Who would you bring?")
        third.titleEntrance = .still
        third.clip?.trimEndMilliseconds = 1_500
        let recipe = EditRecipe(chapters: [first, second, third])
        let preview = try await builder.build(recipe: recipe)
        XCTAssertEqual(preview.timeline.chapters, recipe.timeline())
        XCTAssertEqual(preview.timeline.durationMilliseconds, 14_300)
        let destination = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: destination) }
        let result = try await MediaExporter().export(preview, to: destination)
        XCTAssertEqual(Double(result.technical.durationMilliseconds), 14_300, accuracy: 35)
        let movie = XCTAttachment(data: try Data(contentsOf: result.fileURL),
                                  uniformTypeIdentifier: UTType.mpeg4Movie.identifier)
        movie.name = "5Q Crossfades.mp4"
        movie.lifetime = .keepAlways
        add(movie)

        let live = AVAssetImageGenerator(asset: preview.composition)
        live.videoComposition = preview.videoComposition
        for generator in [live, AVAssetImageGenerator(asset: AVURLAsset(url: destination))] {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            // Sample the top black bar of the square crop to isolate the card
            // from the moving water, and the center band for the question text.
            func sampleFrame(at milliseconds: Int64) async throws -> (red: Int, green: Int, darkest: Int) {
                let rgba = try await pixels(generator, at: milliseconds)
                let bar = (24 * 216 + 40) * 4
                let darkest = stride(from: 176 * 216 * 4, to: 208 * 216 * 4, by: 4)
                    .reduce(255) { min($0, Int(rgba[$1])) }
                return (Int(rgba[bar]), Int(rgba[bar + 1]), darkest)
            }
            // All three card styles dissolve into their clip. Test frames from
            // both sides of the boundary and the middle of the blend.
            for start: Int64 in [0, 4_000, 8_000] {
                let card = try await sampleFrame(at: start + 2_100)
                let blend = try await sampleFrame(at: start + 2_367)
                let answer = try await sampleFrame(at: start + 2_600)
                XCTAssertGreaterThan(card.red, 220)
                XCTAssertTrue((50 ... 225).contains(blend.red))
                XCTAssertLessThan(answer.red, 30)
            }
            for start: Int64 in [4_000, 8_000] {
                let answer = try await sampleFrame(at: start - 400)
                let blend = try await sampleFrame(at: start - 133)
                let card = try await sampleFrame(at: start)
                XCTAssertLessThan(answer.red, 30)
                XCTAssertTrue((50 ... 225).contains(blend.red))
                XCTAssertGreaterThan(card.red, 220)
            }
            let blank = try await sampleFrame(at: 4_000)
            // The question follows the number and handle in the line-by-line fade.
            let beforeQuestion = try await sampleFrame(at: 4_167)
            let appearing = try await sampleFrame(at: 4_433)
            let settled = try await sampleFrame(at: 4_900)
            XCTAssertLessThan(abs(blank.darkest - beforeQuestion.darkest), 10)
            XCTAssertGreaterThan(blank.darkest, appearing.darkest + 20)
            XCTAssertGreaterThan(appearing.darkest, settled.darkest + 20)
            let oldEnding = try await sampleFrame(at: 12_200)
            let blending = try await sampleFrame(at: 12_500)
            let logo = try await sampleFrame(at: 12_800)
            XCTAssertLessThan(oldEnding.green, 30)
            XCTAssertGreaterThan(blending.green, oldEnding.green + 10)
            XCTAssertGreaterThan(logo.green, blending.green + 10)
        }
    }
}
