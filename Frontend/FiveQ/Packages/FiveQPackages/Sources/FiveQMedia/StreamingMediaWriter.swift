@preconcurrency import AVFoundation
import AudioToolbox
import Foundation
import Synchronization
import UniformTypeIdentifiers

/// A single encoder pass over the preview timeline. The initialization segment
/// contains the movie header, then each fragment carries its own sample table.
/// Once written, bytes can be sent immediately without a later header rewrite.
@available(macOS 26, *)
enum StreamingMediaWriter {
    private static let audioBitRate = 128_000

    static func write(
        _ built: BuiltMediaComposition,
        to url: URL,
        segmentHandler: MediaExporter.SegmentHandler?,
        progress: MediaExporter.ProgressHandler?
    ) async throws {
        let reader = try AVAssetReader(asset: built.composition)
        let videoTracks = try await built.composition.loadTracks(withMediaType: .video)
        let audioTracks = try await built.composition.loadTracks(withMediaType: .audio)
        guard !videoTracks.isEmpty else { throw MediaExportError.missingVideoTrack }
        guard !audioTracks.isEmpty else { throw MediaExportError.missingAudioTrack }

        let picture = AVAssetReaderVideoCompositionOutput(videoTracks: videoTracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        picture.videoComposition = built.videoComposition
        picture.alwaysCopiesSampleData = false
        let sound = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: nil)
        sound.audioMix = built.audioMix
        sound.alwaysCopiesSampleData = false

        let file = try SegmentFile(url: url, segmentHandler: segmentHandler)
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.initialSegmentStartTime = .zero
        writer.preferredOutputSegmentInterval = CMTime(value: 1, timescale: 1)
        writer.delegate = file
        writer.metadata = MediaExporter.exportMetadata(for: built)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: MediaOutputContract.width,
            AVVideoHeightKey: MediaOutputContract.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: MediaOutputContract.bitsPerSecond - audioBitRate,
                AVVideoExpectedSourceFrameRateKey: MediaOutputContract.framesPerSecond,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: false
            ]
        ])
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVEncoderBitRateKey: audioBitRate,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2
        ])
        guard reader.canAdd(picture), writer.canAdd(video) else { throw MediaExportError.incompatiblePreset }
        let videoSource = reader.outputProvider(for: picture)
        let videoSink = writer.inputPixelBufferReceiver(for: video, pixelBufferAttributes: nil)
        guard reader.canAdd(sound), writer.canAdd(audio) else { throw MediaExportError.incompatiblePreset }
        let audioSource = reader.outputProvider(for: sound)
        let audioSink = writer.inputReceiver(for: audio)

        do {
            try Task.checkCancellation()
            try reader.start()
            try writer.start()
            writer.startSession(atSourceTime: .zero)
            // The encoder backpressures each track until the other catches up.
            // Drain them concurrently with at most one sample in flight per track.
            async let images: Void = copyVideo(
                from: videoSource, to: videoSink, file: file,
                durationMs: built.timeline.durationMilliseconds,
                progress: progress
            )
            async let audioSamples: Void = copyAudio(from: audioSource, to: audioSink, file: file)
            _ = try await (images, audioSamples)
            try Task.checkCancellation()
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? MediaExportError.cannotCreateExportSession }
            try file.finish()
        } catch {
            // Both sample tasks have exited. AVFoundation's synchronous
            // cancellation waits on utility work, so let the caller suspend
            // until teardown finishes and it is safe to remove the MP4.
            await withCheckedContinuation { continuation in
                let teardown = DispatchWorkItem(qos: .utility) {
                    if reader.status == .reading { reader.cancelReading() }
                    if writer.status == .writing { writer.cancelWriting() }
                    continuation.resume()
                }
                DispatchQueue.global(qos: .utility).async(execute: teardown)
            }
            throw error
        }
    }

    private typealias Source = AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>

    private static func copyAudio(
        from source: sending Source, to sink: sending AVAssetWriterInput.SampleBufferReceiver, file: SegmentFile
    ) async throws {
        defer { sink.finish() }
        while let sample = try await source.next() {
            try Task.checkCancellation()
            try file.checkWrite()
            try await sink.append(sample)
        }
    }

    private static func copyVideo(
        from source: sending Source, to sink: sending AVAssetWriterInput.PixelBufferReceiver,
        file: SegmentFile, durationMs: Int, progress: MediaExporter.ProgressHandler?
    ) async throws {
        defer { sink.finish() }
        let fps = CMTimeScale(MediaOutputContract.framesPerSecond)
        // Fragmented AAC includes its priming delay. Keep the last complete
        // frame so container rounding stays within the server's 100ms tolerance.
        let frames = CMTime(value: Int64(durationMs), timescale: 1_000)
            .convertScale(fps, method: .roundTowardZero).value
        // Held title cards arrive as a single sample. Display the same
        // pixels until the next timestamp, without recompositing the title.
        var index: Int64 = 0
        var previous: CVReadOnlyPixelBuffer?
        while true {
            try Task.checkCancellation()
            try file.checkWrite()
            let next = try await source.next()
            let end = next?.presentationTimeStamp.convertScale(fps, method: .roundHalfAwayFromZero).value ?? frames
            if let previous {
                while index < min(end, frames) {
                    try Task.checkCancellation()
                    try await sink.append(previous, with: CMTime(value: index, timescale: fps))
                    if index.isMultiple(of: 6) { await progress?(Double(index) / Double(frames)) }
                    index += 1
                }
            }
            guard let next else { break }
            if case let .pixelBuffer(image) = next.content { previous = image }
        }
        guard index == frames else { throw MediaExportError.missingVideoTrack }
    }
}

/// AVFoundation delivers fragments on its own queue. Write synchronously to
/// keep memory bounded and forward disk errors to the sample pumps.
private final class SegmentFile: NSObject, AVAssetWriterDelegate, Sendable {
    private let handle: FileHandle
    private let failure = Mutex<(any Error)?>(nil)

    private let segmentHandler: MediaExporter.SegmentHandler?

    init(url: URL, segmentHandler: MediaExporter.SegmentHandler?) throws {
        self.segmentHandler = segmentHandler
        try Data().write(to: url, options: .withoutOverwriting)
        self.handle = try FileHandle(forWritingTo: url)
    }

    func assetWriter(
        _ writer: AVAssetWriter, didOutputSegmentData segmentData: Data, segmentType: AVAssetSegmentType
    ) {
        failure.withLock { problem in
            guard problem == nil else { return }
            do {
                try handle.write(contentsOf: segmentData)
                try segmentHandler?(Int64(handle.offset()), false)
            } catch {
                problem = error
            }
        }
    }

    func checkWrite() throws {
        if let error = failure.withLock({ $0 }) { throw error }
    }

    func finish() throws {
        try checkWrite()
        let byteCount = try handle.offset()
        try handle.close()
        segmentHandler?(Int64(byteCount), true)
    }
}
