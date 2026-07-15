import CoreTransferable
import Foundation
import ImageIO
import UniformTypeIdentifiers
import UIKit

struct TransferProfileImage: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { image in
            SentTransferredFile(image.url)
        } importing: { received in
            let sourceExtension = received.file.pathExtension
            let fileExtension = sourceExtension.isEmpty ? "image" : sourceExtension.lowercased()
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString).\(fileExtension)")
            try FileManager.default.copyItem(at: received.file, to: destination)
            return Self(url: destination)
        }
    }
}

enum ProfileImageProcessingError: Error, Equatable {
    case unreadableImage
    case encodingFailed
    case encodedImageTooLarge
}

enum ProfileImageProcessor {
    nonisolated static let outputPixelSize = 512
    nonisolated static let maximumByteCount = 1_024 * 1_024

    nonisolated static func makeJPEG(from sourceURL: URL) throws -> Data {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
            throw ProfileImageProcessingError.unreadableImage
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: outputPixelSize * 2,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            options as CFDictionary
        ) else {
            throw ProfileImageProcessingError.unreadableImage
        }

        let side = min(thumbnail.width, thumbnail.height)
        let crop = CGRect(
            x: CGFloat((thumbnail.width - side) / 2),
            y: CGFloat((thumbnail.height - side) / 2),
            width: CGFloat(side),
            height: CGFloat(side)
        )
        guard let square = thumbnail.cropping(to: crop) else {
            throw ProfileImageProcessingError.unreadableImage
        }

        let size = CGSize(width: outputPixelSize, height: outputPixelSize)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let data = renderer.jpegData(withCompressionQuality: 0.84) { context in
            UIColor.systemBackground.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIImage(cgImage: square).draw(in: CGRect(origin: .zero, size: size))
        }
        guard !data.isEmpty else { throw ProfileImageProcessingError.encodingFailed }
        guard data.count <= maximumByteCount else {
            throw ProfileImageProcessingError.encodedImageTooLarge
        }
        return data
    }
}
