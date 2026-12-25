@preconcurrency import AVFoundation
import FiveQDomain
import FiveQMedia
import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import FiveQ

nonisolated final class CreatorCustomizationTests: XCTestCase {
    func testEachAnswerDecodesIndependentlyAfterReorder() async throws {
        let sample = try XCTUnwrap(
            Bundle(for: CreatorCustomizationTests.self).url(forResource: "FiveQSample", withExtension: "mp4")
        )
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let importer = LocalVideoImporter(mediaRoot: root)
        let builder = MediaCompositionBuilder(mediaResolver: RootedLocalMediaResolver(rootDirectory: root))

        // The waves move throughout the sample. Take five distinct one-second
        // cuts from separate imports and identify each by its midpoint frame.
        func pixels(_ generator: AVAssetImageGenerator, at time: CMTime) async throws -> [UInt8] {
            let (frame, _) = try await generator.image(at: time)
            let context = try XCTUnwrap(CGContext(
                data: nil, width: 144, height: 256, bitsPerComponent: 8, bytesPerRow: 144,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            context.draw(frame, in: CGRect(x: 0, y: 0, width: 144, height: 256))
            let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            return Array(UnsafeBufferPointer(start: bytes, count: 144 * 256))
        }

        let original = AVAssetImageGenerator(asset: AVURLAsset(url: sample))
        original.requestedTimeToleranceBefore = .zero
        original.requestedTimeToleranceAfter = .zero
        var references: [[UInt8]] = []
        var chapters: [EditChapter] = []
        for index in 0 ..< 5 {
            let source = try await importer.importVideo(from: sample)
            let start = index * 1_000
            references.append(try await pixels(original, at: CMTime(value: Int64(start + 500), timescale: 1_000)))
            chapters.append(EditChapter(
                questionID: UUID(), questionText: "Question \(index + 1)?",
                asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"),
                clip: ClipEdit(source: source.reference, trimStartMilliseconds: start, trimEndMilliseconds: start + 1_000),
                transition: index == 0 ? .colorDip : .cut
            ))
        }

        for order in [[0, 1, 2, 3, 4], [1, 2, 3, 4, 0]] {
            let recipe = EditRecipe(chapters: order.map { chapters[$0] })
            let built = try await builder.build(recipe: recipe)
            let generator = AVAssetImageGenerator(asset: built.composition)
            generator.videoComposition = built.videoComposition
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            var trackIDs = Set<CMPersistentTrackID>()
            // Reproduce a jump from answer four to five, then seek backwards.
            for position in [3, 4, 0, 2, 1] {
                let time = CMTime(value: Int64(recipe.timeline()[position].answerRange.start + 500), timescale: 1_000)
                let instruction = try XCTUnwrap(built.videoComposition.instructions.first { $0.timeRange.containsTime(time) })
                let ids = try XCTUnwrap(instruction.requiredSourceTrackIDs as? [NSNumber])
                XCTAssertEqual(ids.count, 1)
                let trackID = try XCTUnwrap(ids.first).int32Value
                XCTAssertTrue(trackIDs.insert(trackID).inserted, "Answers shared video track \(trackID)")

                let actual = try await pixels(generator, at: time)
                let distances = references.map { expected in
                    zip(actual, expected).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                }
                let closest = distances.indices.min { distances[$0] < distances[$1] }
                XCTAssertEqual(closest, order[position], "Wrong decoded frame at answer \(position + 1) in order \(order)")
            }
        }
    }

    @MainActor
    func testCustomizedDraftExport() async throws {
        let dependencies = try AppDependencies.mock()
        let editor = CreatorModel(draftID: nil, dependencies: dependencies)
        let source = try XCTUnwrap(
            Bundle(for: CreatorCustomizationTests.self).url(forResource: "FiveQSample", withExtension: "mp4")
        )
        let imported = try await dependencies.videoImporter.importVideo(from: source)
        let file = dependencies.persistence.mediaRoot.appending(path: imported.reference.relativePath)
        defer { try? FileManager.default.removeItem(at: file) }

        let blue = TransitionAccentColor(red: 20, green: 56, blue: 82)
        let sand = TransitionAccentColor(red: 254, green: 222, blue: 183)
        editor.recipe.chapters = [
            EditChapter(
                questionID: UUID(),
                questionText: "Where do you go to unwind?",
                asker: ProfileSummary(id: UUID(), handle: "maya", displayName: "Maya"),
                clip: ClipEdit(source: imported.reference, trimEndMilliseconds: 3_000),
                titleCardDurationMilliseconds: 2_500,
                theme: .accent, titleColor: blue, titleFont: .serif,
                titleAlignment: .center, titleEntrance: .fade,
                transition: .colorDip,
                transitionAccentColor: TransitionAccentColor(red: 233, green: 137, blue: 101)
            ),
            EditChapter(
                questionID: UUID(),
                questionText: "What sound takes you there?",
                asker: ProfileSummary(id: UUID(), handle: "alex", displayName: "Alex"),
                clip: ClipEdit(source: imported.reference, trimStartMilliseconds: 3_000, trimEndMilliseconds: 6_000),
                titleCardDurationMilliseconds: 2_500,
                theme: .accent, titleColor: sand, titleFont: .rounded,
                titleAlignment: .leading, titleEntrance: .slide,
                transition: .crossfade
            )
        ]

        let track = try XCTUnwrap(BundledMusicLibrary.shared.tracks.first)
        let selection = MusicSelection(trackID: track.id, source: .bundled, musicVolume: 0.25)
        editor.applyMusicToAll(selection)
        XCTAssertTrue(editor.recipe.chapters.allSatisfy { $0.music == selection })
        let beforeReorder = editor.recipe.chapters
        editor.move(from: IndexSet(integer: 1), to: 0)
        XCTAssertEqual(editor.recipe.chapters, Array(beforeReorder.reversed()))
        editor.move(from: IndexSet(integer: 1), to: 0)
        let reopened = CreatorModel(draftID: editor.recipe.id, dependencies: dependencies)
        await reopened.load()
        let recipe = reopened.recipe
        XCTAssertEqual(recipe.chapters, editor.recipe.chapters)
        XCTAssertTrue(recipe.validationErrors().isEmpty)
        for (index, chapter) in recipe.chapters.enumerated() {
            let manifest = PublishChapterManifest(position: index + 1, chapter: chapter)
            XCTAssertNil(manifest.musicTrackID)
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest))
            let fields = try XCTUnwrap(json as? [String: Any])
            XCTAssertNil(fields["musicTrackId"])
        }

        let preview = try await dependencies.compositionBuilder.build(recipe: recipe)
        XCTAssertEqual(preview.timeline.durationMilliseconds, 13_600)
        // Both answer inputs must survive alongside the continuous soundtrack.
        XCTAssertGreaterThanOrEqual(preview.audioMix.inputParameters.count, 3)
        let destination = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: destination) }
        let result = try await dependencies.mediaExporter.export(preview, to: destination)
        XCTAssertEqual(result.technical.audioCodec, "aac ")
        XCTAssertLessThanOrEqual(abs(result.technical.durationMilliseconds - preview.timeline.durationMilliseconds), 35)
        try await verifyExportedCards(url: result.fileURL, expected: [blue, sand], timeline: preview.timeline)

        let attachment = XCTAttachment(
            data: try Data(contentsOf: result.fileURL), uniformTypeIdentifier: UTType.mpeg4Movie.identifier
        )
        attachment.name = "5Q Creator Preview.mp4"
        attachment.lifetime = .keepAlways
        add(attachment)

        reopened.applyMusicToAll(nil)
        let cleared = try XCTUnwrap(dependencies.persistence.recipe(id: recipe.id))
        XCTAssertTrue(cleared.chapters.allSatisfy { $0.music == nil })
    }

    func testCatalogAndLegacyTracksRetainPublishIdentifier() throws {
        let id = UUID()
        var chapter = EditChapter(
            questionID: UUID(), questionText: "Where are you?",
            asker: ProfileSummary(id: UUID(), handle: "maya", displayName: "Maya")
        )
        for selection in [MusicSelection(trackID: id, source: .catalog), MusicSelection(trackID: id)] {
            chapter.music = selection
            let manifest = PublishChapterManifest(position: 1, chapter: chapter)
            XCTAssertEqual(manifest.musicTrackID, id)
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest))
            let fields = try XCTUnwrap(json as? [String: Any])
            XCTAssertEqual(fields["musicTrackId"] as? String, id.uuidString.lowercased())
        }
    }
}

/// Sample outside the type after the entrance, allowing for H.264 color conversion.
private func verifyExportedCards(
    url: URL, expected: [TransitionAccentColor], timeline: CompositionTimeline
) async throws {
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    generator.maximumSize = CGSize(width: 54, height: 96)
    for (chapter, color) in zip(timeline.chapters, expected) {
        let time = CMTime(value: CMTimeValue(chapter.titleRange.start + 1_000), timescale: 1_000)
        let (frame, _) = try await generator.image(at: time)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 54, height: 96, bitsPerComponent: 8, bytesPerRow: 54 * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(frame, in: CGRect(x: 0, y: 0, width: 54, height: 96))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let pixel = bytes.advanced(by: (5 * 54 + 3) * 4)
        for (index, component) in [color.red, color.green, color.blue].enumerated() {
            XCTAssertLessThanOrEqual(abs(Int(pixel[index]) - Int(component)), 35)
        }
    }
}
