@preconcurrency import AVFoundation
import FiveQData
import FiveQDomain
import FiveQMedia
import UniformTypeIdentifiers
import XCTest
@testable import FiveQ

nonisolated final class StreamingExportTests: XCTestCase {
    private func composition() async throws -> BuiltMediaComposition {
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "FiveQSample", withExtension: "mp4"))
        let builder = MediaCompositionBuilder(
            mediaResolver: RootedLocalMediaResolver(rootDirectory: sample.deletingLastPathComponent())
        )
        let chapters = ["Where do you go to unwind?", "What do you hear?"].map { question in
            EditChapter(
                questionID: UUID(), questionText: question,
                asker: ProfileSummary(id: UUID(), handle: "maya", displayName: "Maya"),
                clip: ClipEdit(source: LocalMediaReference(relativePath: sample.lastPathComponent),
                               trimEndMilliseconds: 4_500),
                titleCardDurationMilliseconds: 2_500, titleEntrance: .fade, transition: .cut
            )
        }
        return try await builder.build(recipe: EditRecipe(chapters: chapters))
    }

    func testPartialOutputIsImmutableAndFinishedMovieSeeks() async throws {
        let built = try await composition()
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).mp4")
        defer {
            if FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.removeItem(at: url) }
        }
        let probe = FragmentProbe()
        let sink = PartSink()
        let upload = RenderPartUpload(repository: sink, attemptID: UUID()) { _ in }
        async let staged = upload.stage(file: url)
        let result = try await MediaExporter().export(
            built, to: url, streaming: true,
            progressHandler: { await probe.observe(url, progress: $0) },
            segmentHandler: { upload.didWrite(byteLength: $0, closed: $1) }
        )
        await upload.finish(byteLength: result.container.byteCount, checksumSHA256: result.container.sha256)
        let parts = try await staged
        let received = await sink.received
        let bytes = try Data(contentsOf: url)
        XCTAssertGreaterThan(parts.count, 1)
        XCTAssertEqual(parts.reduce(into: Data()) { $0.append(received[$1.index] ?? Data()) }, bytes)
        let prefix = await probe.prefix
        XCTAssertFalse(prefix.isEmpty)
        XCTAssertTrue(bytes.starts(with: prefix))
        XCTAssertLessThan(prefix.count, bytes.count)
        let lastProgress = await probe.progress
        XCTAssertEqual(lastProgress, 1)
        XCTAssertTrue(result.container.isOptimizedForNetworkUse)
        XCTAssertEqual(result.technical.width, 1_080)
        XCTAssertEqual(result.technical.height, 1_920)
        XCTAssertEqual(result.technical.nominalFramesPerSecond, 30, accuracy: 0.05)
        XCTAssertEqual(Double(result.technical.durationMilliseconds), 16_000, accuracy: 100)
        XCTAssertEqual(result.coverFrameMillisecondsByChapter, built.coverFrameMillisecondsByChapter)

        let movie = XCTAttachment(data: bytes, uniformTypeIdentifier: UTType.mpeg4Movie.identifier)
        movie.name = "5Q Streaming Export.mp4"
        movie.lifetime = .keepAlways
        add(movie)

        let asset = AVURLAsset(url: url)
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for second in [15, 11, 4, 1] {
            let (frame, actual) = try await generator.image(at: CMTime(value: Int64(second), timescale: 1))
            XCTAssertEqual(actual.seconds, Double(second), accuracy: 1.0 / 30)
            XCTAssertEqual(frame.width, 1_080)
            XCTAssertEqual(frame.height, 1_920)
        }
    }

    func testFractionalTrimKeepsMusicOnCardAndDucksItDuringAnswer() async throws {
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "FiveQSample", withExtension: "mp4"))
        let track = try XCTUnwrap(BundledMusicLibrary.shared.tracks.first)
        let chapter = EditChapter(
            questionID: UUID(), questionText: "Where did you go?",
            asker: ProfileSummary(id: UUID(), handle: "maya", displayName: "Maya"),
            clip: ClipEdit(source: .init(relativePath: sample.lastPathComponent),
                           trimEndMilliseconds: 2_501, filter: .vivid, crop: .centeredSquare),
            titleCardDurationMilliseconds: 2_500, transition: .cut,
            music: MusicSelection(trackID: track.id, source: .bundled, musicVolume: 0, originalAudioVolume: 0)
        )
        let built = try await MediaCompositionBuilder(
            mediaResolver: RootedLocalMediaResolver(rootDirectory: sample.deletingLastPathComponent()),
            musicResolver: BundledMusicLibrary.shared
        ).build(recipe: EditRecipe(chapters: [chapter]))
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).mp4")
        let audio = url.deletingPathExtension().appendingPathExtension("m4a")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: audio)
        }
        let export = try await MediaExporter().export(built, to: url, streaming: true)
        XCTAssertEqual(Double(export.technical.durationMilliseconds), 7_001, accuracy: 100)
        let extract = try XCTUnwrap(AVAssetExportSession(
            asset: AVURLAsset(url: url), presetName: AVAssetExportPresetAppleM4A
        ))
        try await extract.export(to: audio, as: .m4a)
        let rendered = try AVAudioFile(forReading: audio)
        func peak(at second: Double) throws -> Float {
            rendered.framePosition = AVAudioFramePosition(second * rendered.processingFormat.sampleRate)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: rendered.processingFormat, frameCapacity: 8_192))
            try rendered.read(into: buffer)
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            return UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)).map(abs).max() ?? 0
        }
        XCTAssertGreaterThan(try peak(at: 1), 0.01)
        XCTAssertLessThan(try peak(at: 3), 0.001)
    }

    func testCancelRemovesThePartialMovie() async throws {
        try await verifyCancellation(streaming: true)
    }

    func testCancelRemovesTheFallbackMovie() async throws {
        try await verifyCancellation(streaming: false)
    }

    private func verifyCancellation(streaming: Bool) async throws {
        let built = try await composition()
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let exporter = MediaExporter()
        do {
            _ = try await exporter.export(built, to: url, streaming: streaming) { progress in
                if progress > 0.25 { await exporter.cancel() }
            }
            XCTFail("Canceled export completed")
        } catch is CancellationError {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }
}

private actor FragmentProbe {
    private(set) var prefix = Data()
    private(set) var progress = 0.0

    func observe(_ url: URL, progress next: Double) {
        XCTAssertGreaterThanOrEqual(next, progress)
        progress = next
        guard prefix.isEmpty, next < 0.9,
              let info = try? FileManager.default.attributesOfItem(atPath: url.path),
              let length = info[.size] as? NSNumber, length.intValue >= 1_048_576,
              let bytes = try? Data(contentsOf: url) else { return }
        prefix = bytes
    }
}
