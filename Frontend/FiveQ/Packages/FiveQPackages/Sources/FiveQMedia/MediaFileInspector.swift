import CryptoKit
import Foundation

public struct MediaContainerInspection: Equatable, Sendable {
    public let byteCount: Int64
    public let sha256: String
    public let fileTypeOffset: UInt64
    public let movieMetadataOffset: UInt64
    public let mediaDataOffset: UInt64

    public var isOptimizedForNetworkUse: Bool {
        movieMetadataOffset < mediaDataOffset
    }

    public init(
        byteCount: Int64,
        sha256: String,
        fileTypeOffset: UInt64,
        movieMetadataOffset: UInt64,
        mediaDataOffset: UInt64
    ) {
        self.byteCount = byteCount
        self.sha256 = sha256
        self.fileTypeOffset = fileTypeOffset
        self.movieMetadataOffset = movieMetadataOffset
        self.mediaDataOffset = mediaDataOffset
    }
}

public enum MediaContainerInspectionError: Error, Equatable, Sendable {
    case notARegularFile
    case emptyFile
    case malformedBox(offset: UInt64)
    case missingFileTypeBox
    case missingMovieMetadataBox
    case missingMediaDataBox
    case movieMetadataFollowsMediaData
}

extension MediaContainerInspectionError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notARegularFile:
            "The rendered media is not a regular file."
        case .emptyFile:
            "The rendered media file is empty."
        case let .malformedBox(offset):
            "The MP4 contains an invalid box at byte offset \(offset)."
        case .missingFileTypeBox:
            "The file does not contain an MP4 file-type box."
        case .missingMovieMetadataBox:
            "The file does not contain an MP4 movie-metadata box."
        case .missingMediaDataBox:
            "The file does not contain an MP4 media-data box."
        case .movieMetadataFollowsMediaData:
            "The MP4 metadata follows its media payload and is not suitable for progressive playback."
        }
    }
}

/// Performs the local checks whose exact results are frozen into an upload attempt.
///
/// The checksum is streamed instead of loading a potentially 500 MiB render into
/// memory. The ISO-BMFF parser intentionally recognizes only top-level boxes: that
/// is sufficient to prove that `moov` precedes `mdat`, while malformed sizes fail
/// closed rather than being guessed around.
public actor MediaFileInspector {
    private let readChunkSize: Int

    public init(readChunkSize: Int = 1_048_576) {
        self.readChunkSize = max(4_096, readChunkSize)
    }

    public func inspectMP4(at fileURL: URL) throws -> MediaContainerInspection {
        // A progress observer can cache pre-finalization resource values on
        // the URL. Always inspect the size of the completed, open file.
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw MediaContainerInspectionError.notARegularFile
        }

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let byteCount = Int64(try handle.seekToEnd())
        guard byteCount > 0 else {
            throw MediaContainerInspectionError.emptyFile
        }

        let checksum = try sha256(handle: handle)
        try handle.seek(toOffset: 0)
        let boxes = try topLevelBoxes(handle: handle, fileSize: UInt64(byteCount))

        guard let fileType = boxes.first(where: { $0.type == "ftyp" }) else {
            throw MediaContainerInspectionError.missingFileTypeBox
        }
        guard let movieMetadata = boxes.first(where: { $0.type == "moov" }) else {
            throw MediaContainerInspectionError.missingMovieMetadataBox
        }
        guard let mediaData = boxes.first(where: { $0.type == "mdat" }) else {
            throw MediaContainerInspectionError.missingMediaDataBox
        }
        guard movieMetadata.offset < mediaData.offset else {
            throw MediaContainerInspectionError.movieMetadataFollowsMediaData
        }

        return MediaContainerInspection(
            byteCount: byteCount,
            sha256: checksum,
            fileTypeOffset: fileType.offset,
            movieMetadataOffset: movieMetadata.offset,
            mediaDataOffset: mediaData.offset
        )
    }

    private func sha256(handle: FileHandle) throws -> String {
        try handle.seek(toOffset: 0)
        var hasher = SHA256()

        while let data = try handle.read(upToCount: readChunkSize), !data.isEmpty {
            hasher.update(data: data)
        }

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func topLevelBoxes(handle: FileHandle, fileSize: UInt64) throws -> [ISOBox] {
        var boxes: [ISOBox] = []
        var offset: UInt64 = 0

        while offset < fileSize {
            guard fileSize - offset >= 8 else {
                throw MediaContainerInspectionError.malformedBox(offset: offset)
            }

            try handle.seek(toOffset: offset)
            guard let header = try handle.read(upToCount: 16), header.count >= 8 else {
                throw MediaContainerInspectionError.malformedBox(offset: offset)
            }

            let compactSize = UInt64(header.bigEndianUInt32(at: 0))
            let typeData = header.subdata(in: 4..<8)
            guard let type = String(data: typeData, encoding: .ascii) else {
                throw MediaContainerInspectionError.malformedBox(offset: offset)
            }

            let headerSize: UInt64
            let boxSize: UInt64
            switch compactSize {
            case 0:
                headerSize = 8
                boxSize = fileSize - offset
            case 1:
                guard header.count >= 16 else {
                    throw MediaContainerInspectionError.malformedBox(offset: offset)
                }
                headerSize = 16
                boxSize = header.bigEndianUInt64(at: 8)
            default:
                headerSize = 8
                boxSize = compactSize
            }

            guard boxSize >= headerSize,
                  boxSize <= fileSize - offset
            else {
                throw MediaContainerInspectionError.malformedBox(offset: offset)
            }

            boxes.append(ISOBox(type: type, offset: offset))
            offset += boxSize
        }

        return boxes
    }
}

private struct ISOBox {
    let type: String
    let offset: UInt64
}

private extension Data {
    func bigEndianUInt32(at offset: Int) -> UInt32 {
        self[offset..<(offset + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
    }

    func bigEndianUInt64(at offset: Int) -> UInt64 {
        self[offset..<(offset + 8)].reduce(0) { ($0 << 8) | UInt64($1) }
    }
}
