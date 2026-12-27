@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import Foundation
import FiveQDomain

public struct RenderedMediaTechnicalInspection: Equatable, Sendable {
    public let durationMilliseconds: Int
    public let width: Int
    public let height: Int
    public let nominalFramesPerSecond: Double
    public let videoCodec: String
    public let audioCodec: String

    public init(
        durationMilliseconds: Int,
        width: Int,
        height: Int,
        nominalFramesPerSecond: Double,
        videoCodec: String,
        audioCodec: String
    ) {
        self.durationMilliseconds = durationMilliseconds
        self.width = width
        self.height = height
        self.nominalFramesPerSecond = nominalFramesPerSecond
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
    }
}

public struct MediaExportResult: Equatable, Sendable {
    public let fileURL: URL
    public let container: MediaContainerInspection
    public let technical: RenderedMediaTechnicalInspection
    public let coverFrameMillisecondsByChapter: [UUID: Int]

    public init(
        fileURL: URL,
        container: MediaContainerInspection,
        technical: RenderedMediaTechnicalInspection,
        coverFrameMillisecondsByChapter: [UUID: Int]
    ) {
        self.fileURL = fileURL
        self.container = container
        self.technical = technical
        self.coverFrameMillisecondsByChapter = coverFrameMillisecondsByChapter
    }
}

public enum MediaExportError: Error, Equatable, Sendable {
    case destinationExists
    case incompatiblePreset
    case cannotCreateExportSession
    case missingVideoTrack
    case missingAudioTrack
    case invalidVideoCodec(String)
    case invalidAudioCodec(String)
    case invalidDimensions(width: Int, height: Int)
    case invalidFrameRate(Double)
    case invalidDuration(expected: Int, actual: Int)
    case exceedsMaximumByteCount(Int64)
}

extension MediaExportError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .destinationExists:
            "The export destination already exists."
        case .incompatiblePreset:
            "The H.264 1080p export preset is not compatible with this composition."
        case .cannotCreateExportSession:
            "AVFoundation could not create the export session."
        case .missingVideoTrack:
            "The exported MP4 does not contain a video track."
        case .missingAudioTrack:
            "The exported MP4 does not contain an AAC audio track."
        case let .invalidVideoCodec(codec):
            "The exported video codec is \(codec), not H.264."
        case let .invalidAudioCodec(codec):
            "The exported audio codec is \(codec), not AAC."
        case let .invalidDimensions(width, height):
            "The exported video is \(width)x\(height), not 1080x1920."
        case let .invalidFrameRate(rate):
            "The exported video frame rate is \(rate), not 30 fps."
        case let .invalidDuration(expected, actual):
            "The exported duration is \(actual) ms; the canonical timeline is \(expected) ms."
        case let .exceedsMaximumByteCount(bytes):
            "The exported media is \(bytes) bytes and exceeds the upload limit."
        }
    }
}

/// `AVAssetExportSession.progress` is documented as observable while export
/// runs. This tiny wrapper makes that thread-safe read explicit to Swift's
/// strict-concurrency checker while the actor remains the sole mutating owner
/// of the export session.
private final class ExportProgressSource: @unchecked Sendable {
    private let session: AVAssetExportSession

    init(session: AVAssetExportSession) {
        self.session = session
    }

    var fraction: Double { Double(session.progress) }
}

/// Exports the exact composition used for preview and then independently
/// verifies the upload contract before returning a checksum to the caller.
public actor MediaExporter {
    /// The streaming writer reports the immutable prefix after every fragment.
    /// On close the uploader can start the tail while local checks run.
    public typealias SegmentHandler = @Sendable (_ byteCount: Int64, _ closed: Bool) -> Void
    public typealias ProgressHandler = @Sendable (Double) async -> Void

    private let fileInspector: MediaFileInspector
    private var activeExport: Task<Void, Error>?

    public init(
        fileInspector: MediaFileInspector = MediaFileInspector()
    ) {
        self.fileInspector = fileInspector
    }

    public func export(
        _ built: BuiltMediaComposition,
        to destinationURL: URL,
        overwrite: Bool = false,
        streaming: Bool = false,
        progressHandler: ProgressHandler? = nil,
        segmentHandler: SegmentHandler? = nil
    ) async throws -> MediaExportResult {
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            guard overwrite else { throw MediaExportError.destinationExists }
            try FileManager.default.removeItem(at: destinationURL)
        }

        do {
            try Task.checkCancellation()
            let task = Task {
                try Task.checkCancellation()
                if streaming {
                    guard #available(macOS 26, *) else { throw MediaExportError.incompatiblePreset }
                    try await StreamingMediaWriter.write(
                        built, to: destinationURL, segmentHandler: segmentHandler, progress: progressHandler
                    )
                } else {
                    try await exportCompleteFile(built, to: destinationURL, progressHandler: progressHandler)
                }
            }
            activeExport = task
            defer { if activeExport == task { activeExport = nil } }
            try await withTaskCancellationHandler {
                let outcome = await task.result
                if task.isCancelled { throw CancellationError() }
                try outcome.get()
            } onCancel: {
                DispatchQueue.global(qos: .utility).async { task.cancel() }
            }
            try Task.checkCancellation()
            async let inspection = fileInspector.inspectMP4(at: destinationURL)
            let technical = try await inspectTechnicalContract(
                at: destinationURL,
                expectedDurationMilliseconds: built.timeline.durationMilliseconds
            )
            let container = try await inspection
            guard container.byteCount <= FiveQLimits.maximumUploadBytes else {
                throw MediaExportError.exceedsMaximumByteCount(container.byteCount)
            }
            try Task.checkCancellation()
            await progressHandler?(1)
            return MediaExportResult(
                fileURL: destinationURL,
                container: container,
                technical: technical,
                coverFrameMillisecondsByChapter: built.coverFrameMillisecondsByChapter
            )
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            throw error
        }
    }

    private func exportCompleteFile(
        _ built: BuiltMediaComposition,
        to destinationURL: URL,
        progressHandler: ProgressHandler?
    ) async throws {
        let preset = AVAssetExportPreset1920x1080
        let compatible = await AVAssetExportSession.compatibility(
            ofExportPreset: preset,
            with: built.composition,
            outputFileType: .mp4
        )
        guard compatible else { throw MediaExportError.incompatiblePreset }
        guard let session = AVAssetExportSession(asset: built.composition, presetName: preset) else {
            throw MediaExportError.cannotCreateExportSession
        }

        session.videoComposition = built.videoComposition
        session.audioMix = built.audioMix
        session.shouldOptimizeForNetworkUse = true
        session.metadata = Self.exportMetadata(for: built)
        // Budget the initial encode. A second compression pass would repeat
        // work and lose detail. The actual size and duration are checked below.
        session.fileLengthLimit = min(
            FiveQLimits.maximumUploadBytes,
            MediaOutputContract.exportByteBudget(durationMilliseconds: built.timeline.durationMilliseconds)
        )
        try Task.checkCancellation()
        let progressSource = ExportProgressSource(session: session)

        let progressMonitor = Task { [progressSource] in
            while !Task.isCancelled {
                await progressHandler?(progressSource.fraction)
                do {
                    try await Task.sleep(for: .milliseconds(200))
                } catch {
                    return
                }
            }
        }
        defer { progressMonitor.cancel() }
        try await session.export(to: destinationURL, as: .mp4)
    }

    // Cancelling an export invokes AVFoundation's cancellation handler
    // synchronously on the caller's thread, including a tap on Cancel.
    // Suspend until the request is delivered. The export waits for teardown
    // before deleting its file, even when called from a progress callback.
    public func cancel() async {
        guard let task = activeExport else { return }
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                task.cancel()
                continuation.resume()
            }
        }
    }

    private func inspectTechnicalContract(
        at fileURL: URL,
        expectedDurationMilliseconds: Int
    ) async throws -> RenderedMediaTechnicalInspection {
        let asset = AVURLAsset(url: fileURL)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw MediaExportError.missingVideoTrack
        }
        guard let audio = try await asset.loadTracks(withMediaType: .audio).first else {
            throw MediaExportError.missingAudioTrack
        }

        let videoDescriptions = try await video.load(.formatDescriptions)
        let audioDescriptions = try await audio.load(.formatDescriptions)
        guard let videoDescription = videoDescriptions.first else {
            throw MediaExportError.missingVideoTrack
        }
        guard let audioDescription = audioDescriptions.first else {
            throw MediaExportError.missingAudioTrack
        }

        let videoSubtype = CMFormatDescriptionGetMediaSubType(videoDescription)
        let audioSubtype = CMFormatDescriptionGetMediaSubType(audioDescription)
        let videoCodec = Self.fourCharacterCode(videoSubtype)
        let audioCodec = Self.fourCharacterCode(audioSubtype)
        guard videoSubtype == kCMVideoCodecType_H264 else {
            throw MediaExportError.invalidVideoCodec(videoCodec)
        }
        guard audioSubtype == kAudioFormatMPEG4AAC else {
            throw MediaExportError.invalidAudioCodec(audioCodec)
        }

        let naturalSize = try await video.load(.naturalSize)
        let preferredTransform = try await video.load(.preferredTransform)
        let transformed = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let width = Int(abs(transformed.width).rounded())
        let height = Int(abs(transformed.height).rounded())
        guard width == MediaOutputContract.width,
              height == MediaOutputContract.height
        else {
            throw MediaExportError.invalidDimensions(width: width, height: height)
        }

        let frameRate = Double(try await video.load(.nominalFrameRate))
        guard abs(frameRate - Double(MediaOutputContract.framesPerSecond)) <= 0.05 else {
            throw MediaExportError.invalidFrameRate(frameRate)
        }

        let duration = try await asset.load(.duration)
        let actualDuration = Int((duration.seconds * 1_000).rounded())
        guard abs(actualDuration - expectedDurationMilliseconds) <= 100 else {
            throw MediaExportError.invalidDuration(
                expected: expectedDurationMilliseconds,
                actual: actualDuration
            )
        }

        return RenderedMediaTechnicalInspection(
            durationMilliseconds: actualDuration,
            width: width,
            height: height,
            nominalFramesPerSecond: frameRate,
            videoCodec: videoCodec,
            audioCodec: audioCodec
        )
    }

    static func exportMetadata(for built: BuiltMediaComposition) -> [AVMetadataItem] {
        let item = AVMutableMetadataItem()
        item.identifier = .commonIdentifierDescription
        let covers = built.coverFrameMillisecondsByChapter
            .sorted { $0.key.uuidString < $1.key.uuidString }
            .map { "\($0.key.uuidString):\($0.value)" }
            .joined(separator: ",")
        item.value = "fiveq.timelineMs=\(built.timeline.durationMilliseconds);fiveq.covers=\(covers)" as NSString
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        return [item]
    }

    private static func fourCharacterCode(_ value: FourCharCode) -> String {
        let scalars = [24, 16, 8, 0].map { shift in
            UnicodeScalar(Int((value >> FourCharCode(shift)) & 0xff)) ?? UnicodeScalar(0x3f)!
        }
        return String(String.UnicodeScalarView(scalars))
    }
}
