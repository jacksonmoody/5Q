import Foundation
import FiveQDomain

public enum BackgroundUploadTaskPhase: String, Equatable, Sendable {
    case suspended
    case running
    case canceling
    case completed
}

public struct BackgroundUploadTaskSnapshot: Equatable, Sendable {
    public let taskIdentifier: Int
    public let publishJobID: UUID
    public let phase: BackgroundUploadTaskPhase
    public let bytesSent: Int64
    public let bytesExpected: Int64

    public init(
        taskIdentifier: Int,
        publishJobID: UUID,
        phase: BackgroundUploadTaskPhase,
        bytesSent: Int64,
        bytesExpected: Int64
    ) {
        self.taskIdentifier = taskIdentifier
        self.publishJobID = publishJobID
        self.phase = phase
        self.bytesSent = bytesSent
        self.bytesExpected = bytesExpected
    }
}

public enum BackgroundUploadEvent: Equatable, Sendable {
    case queued(publishJobID: UUID, taskIdentifier: Int)
    case progress(publishJobID: UUID, bytesSent: Int64, bytesExpected: Int64)
    case succeeded(publishJobID: UUID, statusCode: Int)
    case failed(publishJobID: UUID, statusCode: Int?, transportErrorCode: Int?)
}

public enum BackgroundUploadError: Error, Equatable, Sendable {
    case invalidSessionIdentifier
    case invalidMethod
    case insecureUploadURL
    case expiredInstruction
    case sourceIsNotAFile
    case emptySource
    case malformedHeader
    case missingRequiredHeader(String)
    case invalidContentType
    case invalidContentLength
    case byteCountMismatch(expected: Int64, actual: Int64)
    case invalidServerSideEncryption
    case checksumMismatch
    case invalidWritePrecondition
}

public protocol BackgroundMediaUploading: Sendable {
    func enqueue(
        fileURL: URL,
        instruction: UploadInstruction,
        publishJobID: UUID,
        now: Date
    ) async throws -> Int
    func reconcile() async -> [BackgroundUploadTaskSnapshot]
    func cancel(publishJobID: UUID) async
}

public extension BackgroundMediaUploading {
    func enqueue(
        fileURL: URL,
        instruction: UploadInstruction,
        publishJobID: UUID
    ) async throws -> Int {
        try await enqueue(
            fileURL: fileURL,
            instruction: instruction,
            publishJobID: publishJobID,
            now: .now
        )
    }
}

public protocol ContinuedMediaProcessingScheduling: Sendable {
    /// App-target adapter for BGContinuedProcessingTask submission. Registration
    /// still belongs in app launch, where the permitted identifier is declared.
    func submit(identifier: String, title: String, subtitle: String) async throws
}

/// A stable, relaunchable, non-discretionary background upload session. Only a
/// durable publish-job UUID is stored in taskDescription; presigned URLs and
/// signed headers never enter logs or events.
public actor BackgroundUploadCoordinator: BackgroundMediaUploading {
    public typealias SystemCompletionHandler = @MainActor @Sendable () -> Void

    private let sessionIdentifier: String
    private let fileInspector: MediaFileInspector
    private let delegate = BackgroundUploadSessionDelegate()
    private var sessionStorage: URLSession?
    private var streams: [UUID: AsyncStream<BackgroundUploadEvent>.Continuation] = [:]
    private var systemCompletionHandler: SystemCompletionHandler?

    public init(
        sessionIdentifier: String,
        fileInspector: MediaFileInspector = MediaFileInspector()
    ) throws {
        guard !sessionIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BackgroundUploadError.invalidSessionIdentifier
        }
        self.sessionIdentifier = sessionIdentifier
        self.fileInspector = fileInspector
    }

    public func enqueue(
        fileURL: URL,
        instruction: UploadInstruction,
        publishJobID: UUID,
        now: Date = .now
    ) async throws -> Int {
        guard instruction.method.uppercased() == "PUT" else {
            throw BackgroundUploadError.invalidMethod
        }
        guard instruction.url.scheme?.lowercased() == "https" else {
            throw BackgroundUploadError.insecureUploadURL
        }
        guard instruction.expiresAt > now else {
            throw BackgroundUploadError.expiredInstruction
        }

        let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw BackgroundUploadError.sourceIsNotAFile }
        let actualByteCount = Int64(values.fileSize ?? 0)
        guard actualByteCount > 0 else { throw BackgroundUploadError.emptySource }

        guard let contentType = header(named: "content-type", in: instruction.requiredHeaders) else {
            throw BackgroundUploadError.missingRequiredHeader("Content-Type")
        }
        guard contentType.lowercased() == "video/mp4" else {
            throw BackgroundUploadError.invalidContentType
        }
        guard let contentLengthValue = header(named: "content-length", in: instruction.requiredHeaders) else {
            throw BackgroundUploadError.missingRequiredHeader("Content-Length")
        }
        guard let expectedByteCount = Int64(
            contentLengthValue.trimmingCharacters(in: .whitespacesAndNewlines)
        ), expectedByteCount > 0 else {
            throw BackgroundUploadError.invalidContentLength
        }
        guard expectedByteCount == actualByteCount else {
            throw BackgroundUploadError.byteCountMismatch(
                expected: expectedByteCount,
                actual: actualByteCount
            )
        }
        guard let encryption = header(
            named: "x-amz-server-side-encryption",
            in: instruction.requiredHeaders
        ) else {
            throw BackgroundUploadError.missingRequiredHeader("x-amz-server-side-encryption")
        }
        guard encryption.caseInsensitiveCompare("AES256") == .orderedSame else {
            throw BackgroundUploadError.invalidServerSideEncryption
        }
        guard let expectedChecksum = header(
            named: "x-amz-checksum-sha256",
            in: instruction.requiredHeaders
        ) else {
            throw BackgroundUploadError.missingRequiredHeader("x-amz-checksum-sha256")
        }
        let inspection = try await fileInspector.inspectMP4(at: fileURL)
        guard Self.base64Checksum(fromHex: inspection.sha256) == expectedChecksum else {
            throw BackgroundUploadError.checksumMismatch
        }
        guard let writePrecondition = header(
            named: "if-none-match",
            in: instruction.requiredHeaders
        ) else {
            throw BackgroundUploadError.missingRequiredHeader("If-None-Match")
        }
        guard writePrecondition == "*" else {
            throw BackgroundUploadError.invalidWritePrecondition
        }

        var request = URLRequest(url: instruction.url)
        request.httpMethod = "PUT"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (name, value) in instruction.requiredHeaders {
            guard !name.isEmpty,
                  !name.contains("\r"),
                  !name.contains("\n"),
                  !value.contains("\r"),
                  !value.contains("\n")
            else {
                throw BackgroundUploadError.malformedHeader
            }
            request.setValue(value, forHTTPHeaderField: name)
        }

        let task = session().uploadTask(with: request, fromFile: fileURL)
        task.taskDescription = publishJobID.uuidString
        task.resume()
        yield(.queued(publishJobID: publishJobID, taskIdentifier: task.taskIdentifier))
        return task.taskIdentifier
    }

    public func reconcile() async -> [BackgroundUploadTaskSnapshot] {
        let tasks = await session().allTasks
        return tasks.compactMap { task in
            guard let description = task.taskDescription,
                  let publishJobID = UUID(uuidString: description)
            else { return nil }
            let phase: BackgroundUploadTaskPhase = switch task.state {
            case .suspended: .suspended
            case .running: .running
            case .canceling: .canceling
            case .completed: .completed
            @unknown default: .canceling
            }
            return BackgroundUploadTaskSnapshot(
                taskIdentifier: task.taskIdentifier,
                publishJobID: publishJobID,
                phase: phase,
                bytesSent: task.countOfBytesSent,
                bytesExpected: task.countOfBytesExpectedToSend
            )
        }
        .sorted { $0.taskIdentifier < $1.taskIdentifier }
    }

    public func cancel(publishJobID: UUID) async {
        let tasks = await session().allTasks
        for task in tasks where task.taskDescription == publishJobID.uuidString {
            task.cancel()
        }
    }

    public func events() -> AsyncStream<BackgroundUploadEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            streams[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeStream(id: id) }
            }
        }
    }

    public func installSystemCompletionHandler(_ handler: @escaping SystemCompletionHandler) {
        systemCompletionHandler = handler
        _ = session()
    }

    public func invalidateAndCancel() {
        sessionStorage?.invalidateAndCancel()
        sessionStorage = nil
    }

    private func session() -> URLSession {
        if let sessionStorage { return sessionStorage }

        delegate.install { [weak self] event in
            Task { await self?.handleDelegateEvent(event) }
        }
        let configuration = URLSessionConfiguration.background(withIdentifier: sessionIdentifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.waitsForConnectivity = true
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        sessionStorage = session
        return session
    }

    private func handleDelegateEvent(_ event: BackgroundSessionDelegateEvent) async {
        switch event {
        case let .progress(description, bytesSent, bytesExpected):
            guard let publishJobID = UUID(uuidString: description) else { return }
            yield(
                .progress(
                    publishJobID: publishJobID,
                    bytesSent: bytesSent,
                    bytesExpected: bytesExpected
                )
            )
        case let .completed(description, statusCode, transportErrorCode):
            guard let publishJobID = UUID(uuidString: description) else { return }
            if transportErrorCode == nil, let statusCode, (200 ..< 300).contains(statusCode) {
                yield(.succeeded(publishJobID: publishJobID, statusCode: statusCode))
            } else {
                yield(
                    .failed(
                        publishJobID: publishJobID,
                        statusCode: statusCode,
                        transportErrorCode: transportErrorCode
                    )
                )
            }
        case .finishedEvents:
            guard let handler = systemCompletionHandler else { return }
            systemCompletionHandler = nil
            await handler()
        }
    }

    private func yield(_ event: BackgroundUploadEvent) {
        for stream in streams.values { stream.yield(event) }
    }

    private func removeStream(id: UUID) {
        streams[id] = nil
    }

    private func header(named expectedName: String, in headers: [String: String]) -> String? {
        headers.first { name, _ in
            name.caseInsensitiveCompare(expectedName) == .orderedSame
        }?.value
    }

    private static func base64Checksum(fromHex hex: String) -> String? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index ..< next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return Data(bytes).base64EncodedString()
    }
}

private enum BackgroundSessionDelegateEvent: Sendable {
    case progress(description: String, bytesSent: Int64, bytesExpected: Int64)
    case completed(description: String, statusCode: Int?, transportErrorCode: Int?)
    case finishedEvents
}

private final class BackgroundUploadSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (BackgroundSessionDelegateEvent) -> Void)?

    func install(handler: @escaping @Sendable (BackgroundSessionDelegateEvent) -> Void) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard let description = task.taskDescription else { return }
        emit(
            .progress(
                description: description,
                bytesSent: totalBytesSent,
                bytesExpected: totalBytesExpectedToSend
            )
        )
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        guard let description = task.taskDescription else { return }
        emit(
            .completed(
                description: description,
                statusCode: (task.response as? HTTPURLResponse)?.statusCode,
                transportErrorCode: (error as NSError?)?.code
            )
        )
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        emit(.finishedEvents)
    }

    private func emit(_ event: BackgroundSessionDelegateEvent) {
        lock.lock()
        let handler = self.handler
        lock.unlock()
        handler?(event)
    }
}
