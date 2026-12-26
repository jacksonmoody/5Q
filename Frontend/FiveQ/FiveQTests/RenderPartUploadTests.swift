import CryptoKit
import FiveQData
import FiveQDomain
import Foundation
import Testing
@testable import FiveQ

actor PartSink: RenderPartRepository {
    private(set) var received: [Int: Data] = [:]
    private(set) var requests: [Int: Int] = [:]

    func uploadPart(
        attemptID: UUID, part: RenderPart, data: Data, progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        requests[part.index, default: 0] += 1
        progress(Int64(data.count / 2))
        if part.index == 0 && requests[0] == 1 { throw URLError(.networkConnectionLost) }
        received[part.index] = data
        progress(part.byteLength)
    }

    func completeUpload(
        attemptID: UUID, byteLength: Int64, checksumSHA256: String, parts: [RenderPart]
    ) async throws -> PublishAttempt {
        Issue.record("Only the publisher may commit a fully inspected render")
        throw RenderPartError.invalidRender
    }
}

@Suite("Uploading during export")
struct RenderPartUploadTests {
    @Test("Transfers the immutable prefix before render completion, retries once and preserves the final short part")
    func tailWhileWriting() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = PartSink()
        let upload = RenderPartUpload(repository: sink, attemptID: UUID()) { _ in }
        let block = 1_024 * 1_024
        let first = Data(repeating: 0x11, count: block)
        let second = Data(repeating: 0x22, count: 4 * block)
        let tail = Data([1, 2, 3])
        try Data().write(to: url)
        async let staged = upload.stage(file: url)
        let file = try FileHandle(forWritingTo: url)
        try file.write(contentsOf: first)
        upload.didWrite(byteLength: Int64(first.count), closed: false)
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while await sink.received.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(await sink.received == [0: first])
        try file.write(contentsOf: second)
        try file.write(contentsOf: tail)
        let bytes = first + second + tail
        upload.didWrite(byteLength: Int64(bytes.count), closed: false)
        while await sink.received[1] == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await sink.received == [0: first, 1: second])
        try file.close()
        upload.didWrite(byteLength: Int64(bytes.count), closed: true)
        // The last short PUT need not wait for the independent inspection.
        while await sink.received[2] == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await sink.received[2] == tail)
        let checksum = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        await upload.finish(byteLength: Int64(bytes.count), checksumSHA256: checksum)
        let parts = try await staged
        #expect(parts.map(\.index) == [0, 1, 2])
        #expect(await sink.received == [0: first, 1: second, 2: tail])
        #expect(await sink.requests == [0: 2, 1: 1, 2: 1])
    }

    @Test("Closing on a part boundary never creates an extra empty upload")
    func exactBoundary() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = PartSink()
        let upload = RenderPartUpload(repository: sink, attemptID: UUID()) { _ in }
        let block = 1_024 * 1_024
        let bytes = Data(repeating: 0x11, count: 9 * block)
        try bytes.write(to: url)
        let checksum = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let length = Int64(bytes.count)
        async let staged = upload.stage(file: url)
        upload.didWrite(byteLength: length, closed: false)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while await sink.requests.count < 3 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        upload.didWrite(byteLength: length, closed: true)
        await upload.finish(byteLength: length, checksumSHA256: checksum)
        let parts = try await staged
        #expect(parts.map(\.byteLength) == [1_048_576, 4_194_304, 4_194_304])
        #expect(await sink.requests == [0: 2, 1: 1, 2: 1])
    }

    @Test("A changed file cannot produce a committed parts list")
    func mismatchedBytes() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data([5, 6, 7]).write(to: url)
        let upload = RenderPartUpload(repository: PartSink(), attemptID: UUID()) { _ in }
        upload.didWrite(byteLength: 3, closed: true)
        await upload.finish(byteLength: 3, checksumSHA256: String(repeating: "0", count: 64))
        await #expect(throws: RenderPartError.invalidRender) { try await upload.stage(file: url) }
    }

    @Test("Progress never resets on handoff and only reaches the end on confirmation")
    @MainActor
    func progressThroughValidation() throws {
        let deps = try AppDependencies.mock()
        let job = PublishJobRecord(recipeID: UUID())
        let publisher = PublishCoordinator(dependencies: deps, job: job)
        job.stage = .readyToUpload
        job.byteLength = 100
        #expect(publisher.progressFraction == 0.6)
        job.stage = .uploading
        #expect(publisher.progressFraction == 0.6)
        job.stagedBytes = 50
        let partial = publisher.progressFraction
        #expect(partial > 0.6 && partial < 0.95)
        job.progressFraction = 1
        #expect(publisher.progressFraction > partial && publisher.progressFraction < 0.95)
        job.stage = .validating
        #expect(publisher.progressFraction == 0.95)
        job.stage = .succeeded
        #expect(publisher.progressFraction == 1)
    }
}
