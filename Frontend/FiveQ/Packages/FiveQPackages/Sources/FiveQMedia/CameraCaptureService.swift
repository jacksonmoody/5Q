@preconcurrency import AVFoundation
import Foundation

public enum CameraPosition: Sendable {
    case front
    case back
}

public enum CameraCaptureError: Error, Equatable, Sendable {
    case cameraPermissionDenied
    case microphonePermissionDenied
    case cameraUnavailable
    case microphoneUnavailable
    case cannotCreateInput
    case cannotAddInput
    case cannotAddOutput
    case alreadyRecording
    case notRecording
    case destinationExists
    case recordingFailed
}

extension CameraCaptureError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .cameraPermissionDenied:
            "Allow camera access for 5Q in Settings to record an answer."
        case .microphonePermissionDenied:
            "Allow microphone access for 5Q in Settings to record your voice."
        case .microphoneUnavailable:
            "The microphone is unavailable. Check your audio connection and try again."
        case .cameraUnavailable:
            "You can import a video with sound from Photos instead."
        default:
            "Recording couldn’t be completed. Please try again."
        }
    }
}

public final class CameraPreviewSource: @unchecked Sendable {
    public let session: AVCaptureSession

    init(session: AVCaptureSession) {
        self.session = session
    }
}

public protocol CameraCaptureServicing: Sendable {
    func prepare(position: CameraPosition) async throws -> CameraPreviewSource
    func startSession() async
    func stopSession() async
    func startRecording(to destinationURL: URL) async throws
    func stopRecording() async throws -> URL
    func cancelRecording() async
}

/// Actor-isolated capture state. The app remains responsible for presenting
/// the camera/microphone purpose strings before calling `prepare`.
public actor CameraCaptureService: CameraCaptureServicing {
    private let session = AVCaptureSession()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let recordingDelegate = MovieRecordingDelegate()
    private var isConfigured = false
    private var activeDestination: URL?
    private var isFinishingRecording = false
    private var activeSessionOwnerID: UUID?

    public init() {}

    public func prepare(position: CameraPosition = .front) async throws -> CameraPreviewSource {
        guard AVCaptureDevice.default(for: .video) != nil else { throw CameraCaptureError.cameraUnavailable }
        try await requireAuthorization()
        if !isConfigured {
            try configure(position: position)
            isConfigured = true
        }
        return CameraPreviewSource(session: session)
    }

    public func startSession() {
        activeSessionOwnerID = nil
        guard isConfigured, !session.isRunning else { return }
        session.startRunning()
    }

    public func stopSession() async {
        activeSessionOwnerID = nil
        await cancelRecording()
        stopIfUnowned()
    }

    public func startSession(ownerID: UUID) {
        guard isConfigured else { return }
        activeSessionOwnerID = ownerID
        guard !session.isRunning else { return }
        session.startRunning()
    }

    public func stopSession(ownerID: UUID) async {
        guard activeSessionOwnerID == ownerID else { return }
        activeSessionOwnerID = nil
        await cancelRecording()
        stopIfUnowned()
    }

    private func stopIfUnowned() {
        guard activeSessionOwnerID == nil, session.isRunning else { return }
        session.stopRunning()
        #if os(iOS)
        let audio = AVAudioSession.sharedInstance()
        if audio.category == .playAndRecord || audio.category == .record {
            try? audio.setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    public func startRecording(to destinationURL: URL) throws {
        try startRecording(to: destinationURL, limitMilliseconds: nil)
    }

    public func startRecording(to destinationURL: URL, limitMilliseconds: Int?) throws {
        guard isConfigured, session.isRunning else { throw CameraCaptureError.cameraUnavailable }
        guard movieOutput.connection(with: .audio)?.isActive == true else {
            throw CameraCaptureError.microphoneUnavailable
        }
        guard !isFinishingRecording, !movieOutput.isRecording, activeDestination == nil else {
            throw CameraCaptureError.alreadyRecording
        }
        guard !FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw CameraCaptureError.destinationExists
        }

        if let connection = movieOutput.connection(with: .video) {
            if connection.isVideoRotationAngleSupported(90) {
                connection.videoRotationAngle = 90
            }
            #if os(iOS) || targetEnvironment(macCatalyst) || os(tvOS)
            if movieOutput.availableVideoCodecTypes.contains(.h264) {
                movieOutput.setOutputSettings(
                    [AVVideoCodecKey: AVVideoCodecType.h264],
                    for: connection
                )
            }
            #endif
        }
        movieOutput.maxRecordedDuration = limitMilliseconds.map {
            CMTime(value: Int64($0), timescale: 1_000)
        } ?? .invalid
        activeDestination = destinationURL
        recordingDelegate.begin(expectedURL: destinationURL)
        movieOutput.startRecording(to: destinationURL, recordingDelegate: recordingDelegate)
    }

    /// A duration limit or an interruption can finish the file before the
    /// user taps Stop. In either case the caller still collects it via stopRecording.
    public func recordingMilliseconds() -> Int? {
        guard activeDestination != nil, !recordingDelegate.hasFinished else { return nil }
        let time = movieOutput.recordedDuration
        return time.isNumeric ? Int(time.convertScale(1_000, method: .roundTowardZero).value) : 0
    }

    public func stopRecording() async throws -> URL {
        guard let destination = activeDestination else {
            throw CameraCaptureError.notRecording
        }
        // Claim the recording before suspending so view teardown can't
        // replace the delegate's pending stop continuation.
        activeDestination = nil
        isFinishingRecording = true
        defer { isFinishingRecording = false }
        do {
            return try await recordingDelegate.stop(output: movieOutput, expectedURL: destination)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    public func cancelRecording() async {
        guard let destination = activeDestination else { return }
        activeDestination = nil
        isFinishingRecording = true
        defer { isFinishingRecording = false }
        _ = try? await recordingDelegate.stop(output: movieOutput, expectedURL: destination)
        try? FileManager.default.removeItem(at: destination)
    }

    private func requireAuthorization() async throws {
        let cameraAllowed = await authorization(for: .video)
        guard cameraAllowed else { throw CameraCaptureError.cameraPermissionDenied }
        try Task.checkCancellation()
        let microphoneAllowed = await authorization(for: .audio)
        guard microphoneAllowed else { throw CameraCaptureError.microphonePermissionDenied }
    }

    private func authorization(for mediaType: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized:
            true
        case .notDetermined:
            await AVCaptureDevice.requestAccess(for: mediaType)
        case .denied, .restricted:
            false
        @unknown default:
            false
        }
    }

    private func configure(position: CameraPosition) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .high

        let avPosition: AVCaptureDevice.Position = position == .front ? .front : .back
        let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: avPosition)
            ?? AVCaptureDevice.default(for: .video)
        guard let camera else { throw CameraCaptureError.cameraUnavailable }
        guard let microphone = AVCaptureDevice.default(for: .audio) else {
            throw CameraCaptureError.microphoneUnavailable
        }

        let cameraInput: AVCaptureDeviceInput
        let microphoneInput: AVCaptureDeviceInput
        do {
            cameraInput = try AVCaptureDeviceInput(device: camera)
            microphoneInput = try AVCaptureDeviceInput(device: microphone)
        } catch {
            throw CameraCaptureError.cannotCreateInput
        }
        guard session.canAddInput(cameraInput) else {
            throw CameraCaptureError.cannotAddInput
        }
        session.addInput(cameraInput)
        guard session.canAddInput(microphoneInput) else {
            session.removeInput(cameraInput)
            throw CameraCaptureError.cannotAddInput
        }
        session.addInput(microphoneInput)
        guard session.canAddOutput(movieOutput) else {
            session.removeInput(microphoneInput)
            session.removeInput(cameraInput)
            throw CameraCaptureError.cannotAddOutput
        }
        session.addOutput(movieOutput)
    }
}

private final class MovieRecordingDelegate: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, any Error>?
    private var expectedURL: URL?
    private var didStart = false
    private var completedResult: Result<URL, any Error>?

    var hasFinished: Bool {
        lock.withLock { completedResult != nil }
    }

    func begin(expectedURL: URL) {
        lock.lock()
        self.expectedURL = expectedURL
        didStart = false
        completedResult = nil
        lock.unlock()
    }

    func stop(output: AVCaptureMovieFileOutput, expectedURL: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            let completedResult = self.completedResult
            let didStart = self.didStart
            self.completedResult = nil
            if completedResult == nil {
                self.continuation = continuation
                self.expectedURL = expectedURL
            }
            lock.unlock()
            if let completedResult {
                continuation.resume(with: completedResult)
            } else if didStart {
                output.stopRecording()
            }
        }
    }

    // A quick stop can arrive while AVFoundation is still starting up.
    func fileOutput(
        _ output: AVCaptureFileOutput,
        didStartRecordingTo fileURL: URL,
        from connections: [AVCaptureConnection]
    ) {
        lock.lock()
        didStart = true
        let shouldStop = continuation != nil
        lock.unlock()
        if shouldStop { output.stopRecording() }
    }

    func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: (any Error)?
    ) {
        lock.lock()
        let expectedURL = self.expectedURL
        let result: Result<URL, any Error>
        if let error = error as NSError?,
           error.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool != true
        {
            result = .failure(CameraCaptureError.recordingFailed)
        } else if outputFileURL != expectedURL {
            result = .failure(CameraCaptureError.recordingFailed)
        } else {
            result = .success(outputFileURL)
        }
        let continuation = self.continuation
        if continuation == nil { completedResult = result }
        self.continuation = nil
        lock.unlock()

        continuation?.resume(with: result)
    }
}
