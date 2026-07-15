@preconcurrency import AVFoundation
import Foundation
import FiveQDomain

public struct ImportedVideo: Equatable, Sendable {
    public let reference: LocalMediaReference
    public let durationMilliseconds: Int
    public let orientedWidth: Int
    public let orientedHeight: Int

    public init(
        reference: LocalMediaReference,
        durationMilliseconds: Int,
        orientedWidth: Int,
        orientedHeight: Int
    ) {
        self.reference = reference
        self.durationMilliseconds = durationMilliseconds
        self.orientedWidth = orientedWidth
        self.orientedHeight = orientedHeight
    }
}

public enum VideoImportError: Error, Equatable, Sendable {
    case sourceIsNotAFile
    case sourceIsEmpty
    case sourceIsTooLarge
    case noVideoTrack
    case invalidDuration
    case cannotCreateImportDirectory
    case cannotCopySource
}

public protocol VideoImporting: Sendable {
    /// Imports a file-backed URL obtained from PhotosPicker's Transferable
    /// loading flow. The picker and its iCloud progress UI stay in the app.
    func importVideo(from sourceURL: URL) async throws -> ImportedVideo
}

public actor LocalVideoImporter: VideoImporting {
    private let mediaRoot: URL
    private let maximumSourceBytes: Int64
    private let fileManager: FileManager

    public init(
        mediaRoot: URL,
        maximumSourceBytes: Int64 = 2_000_000_000,
        fileManager: FileManager = .default
    ) {
        self.mediaRoot = mediaRoot.standardizedFileURL
        self.maximumSourceBytes = maximumSourceBytes
        self.fileManager = fileManager
    }

    public func importVideo(from sourceURL: URL) async throws -> ImportedVideo {
        let accessedSecurityScope = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessedSecurityScope { sourceURL.stopAccessingSecurityScopedResource() }
        }

        let values = try sourceURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw VideoImportError.sourceIsNotAFile }
        let byteCount = Int64(values.fileSize ?? 0)
        guard byteCount > 0 else { throw VideoImportError.sourceIsEmpty }
        guard byteCount <= maximumSourceBytes else { throw VideoImportError.sourceIsTooLarge }

        let importDirectory = mediaRoot.appendingPathComponent("imports", isDirectory: true)
        do {
            try fileManager.createDirectory(
                at: importDirectory,
                withIntermediateDirectories: true
            )
        } catch {
            throw VideoImportError.cannotCreateImportDirectory
        }

        let sourceExtension = sourceURL.pathExtension
        let fileExtension = sourceExtension.isEmpty ? "mov" : sourceExtension.lowercased()
        let relativePath = "imports/\(UUID().uuidString).\(fileExtension)"
        let destination = mediaRoot.appendingPathComponent(relativePath, isDirectory: false)
        do {
            try fileManager.copyItem(at: sourceURL, to: destination)
        } catch {
            throw VideoImportError.cannotCopySource
        }

        do {
            let asset = AVURLAsset(url: destination)
            guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
                throw VideoImportError.noVideoTrack
            }
            let duration = try await asset.load(.duration)
            guard duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0 else {
                throw VideoImportError.invalidDuration
            }
            let naturalSize = try await videoTrack.load(.naturalSize)
            let transform = try await videoTrack.load(.preferredTransform)
            let oriented = CGRect(origin: .zero, size: naturalSize).applying(transform)
            let reference = LocalMediaReference(
                relativePath: relativePath,
                originalFilename: sourceURL.lastPathComponent
            )
            return ImportedVideo(
                reference: reference,
                durationMilliseconds: Int((duration.seconds * 1_000).rounded()),
                orientedWidth: Int(abs(oriented.width).rounded()),
                orientedHeight: Int(abs(oriented.height).rounded())
            )
        } catch {
            try? fileManager.removeItem(at: destination)
            throw error
        }
    }
}
