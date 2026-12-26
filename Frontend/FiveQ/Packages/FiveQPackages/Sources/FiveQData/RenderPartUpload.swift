import CryptoKit
import FiveQDomain
import Foundation

public struct RenderPart: Codable, Equatable, Sendable {
    public let index: Int
    public let byteLength: Int64
    public let checksumSha256: String

    init(index: Int, data: Data) {
        self.index = index
        byteLength = Int64(data.count)
        checksumSha256 = SHA256.hash(data: data).hexString
    }
}

private extension SHA256.Digest {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

/// Only repositories that support staged uploads opt in. The server cannot
/// start validation until the caller separately commits the inspected MP4.
public protocol RenderPartRepository: Sendable {
    func uploadPart(
        attemptID: UUID,
        part: RenderPart,
        data: Data,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws

    func completeUpload(
        attemptID: UUID,
        byteLength: Int64,
        checksumSHA256: String,
        parts: [RenderPart]
    ) async throws -> PublishAttempt
}

public enum RenderPartError: Error, Equatable, Sendable {
    case invalidInstruction
    case rejected(Int)
    case invalidRender
}

/// Follows only the append-only segment writer. A normal AVAssetExportSession
/// may relocate the MP4 header at the end and must never use this path.
public actor RenderPartUpload {
    private static let initialSize: Int64 = 1_024 * 1_024
    private static let partSize: Int64 = 4 * initialSize
    private let repository: any RenderPartRepository
    private let attemptID: UUID
    // Keep only the newest length. The file itself holds the backlog, even
    // when the network falls minutes behind the encoder.
    private let writes = AsyncStream<(length: Int64, closed: Bool)>.makeStream(
        bufferingPolicy: .bufferingNewest(1)
    )
    private var finalSize: Int64?
    private var finalChecksum: String?
    private var sent: [Int: Int64] = [:]
    private let onProgress: @Sendable (Int64) async -> Void

    public init(
        repository: any RenderPartRepository,
        attemptID: UUID,
        onProgress: @escaping @Sendable (Int64) async -> Void
    ) {
        self.repository = repository
        self.attemptID = attemptID
        self.onProgress = onProgress
    }

    /// The segment writer calls this after each append and once on close.
    /// Closing permits a short final part, but never authorizes a commit.
    public nonisolated func didWrite(byteLength: Int64, closed: Bool) {
        writes.continuation.yield((byteLength, closed))
    }

    /// The caller has inspected the closed file and persisted it for retries.
    public func finish(byteLength: Int64, checksumSHA256: String) {
        finalSize = byteLength
        finalChecksum = checksumSHA256
        writes.continuation.finish()
    }

    public func stage(file: URL) async throws -> [RenderPart] {
        var offset: Int64 = 0
        var parts: [RenderPart] = []
        var hasher = SHA256()
        let maximum = FiveQLimits.maximumUploadBytes
        // Overlap signing with PUTs. Keep at most three parts (12 MiB of
        // payload) in flight, regardless of the length of the video.
        try await withThrowingTaskGroup(of: Void.self) { group in
            var inFlight = 0
            for await (length, closed) in writes.stream {
                try Task.checkCancellation()
                guard (offset...maximum).contains(length) else { throw RenderPartError.invalidRender }
                while offset < length {
                    let limit = parts.isEmpty ? Self.initialSize : Self.partSize
                    let count = min(limit, length - offset)
                    guard count == limit || closed else { break }
                    if inFlight == 3 {
                        try await group.next()
                        inFlight -= 1
                    }
                    try Task.checkCancellation()
                    let data = try Self.read(file, at: offset, count: Int(count))
                    let part = RenderPart(index: parts.count, data: data)
                    hasher.update(data: data)
                    parts.append(part)
                    offset += count
                    inFlight += 1
                    group.addTask { try await self.send(part, data: data) }
                }
            }
            try Task.checkCancellation()
            try await group.waitForAll()
        }
        try Task.checkCancellation()
        guard offset > 0, offset == finalSize, hasher.finalize().hexString == finalChecksum else {
            throw RenderPartError.invalidRender
        }
        return parts
    }

    private static func read(_ file: URL, at offset: Int64, count: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        guard let data = try handle.read(upToCount: count), data.count == count else {
            throw RenderPartError.invalidRender
        }
        return data
    }

    private func send(_ part: RenderPart, data: Data) async throws {
        for retry in 0...1 {
            try Task.checkCancellation()
            do {
                try await repository.uploadPart(attemptID: attemptID, part: part, data: data) { [weak self] bytes in
                    Task { await self?.report(bytes: bytes, part: part) }
                }
                await report(bytes: part.byteLength, part: part)
                return
            } catch {
                try Task.checkCancellation()
                guard retry == 0 else { throw error }
                try await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    private func report(bytes: Int64, part: RenderPart) async {
        let count = min(bytes, part.byteLength)
        let previous = sent[part.index, default: 0]
        guard count > previous, count == part.byteLength || count - previous >= 128 * 1_024 else { return }
        sent[part.index] = count
        await onProgress(sent.values.reduce(0, +))
    }
}
