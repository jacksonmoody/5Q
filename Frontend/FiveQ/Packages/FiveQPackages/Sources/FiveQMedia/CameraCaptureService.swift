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
    private var activeSessionOwnerID: UUID?

    public init() {}

    public func prepare(position: CameraPosition = .front) async throws -> CameraPreviewSource {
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
        guard session.isRunning else { return }
        session.stopRunning()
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
        guard activeSessionOwnerID == nil, session.isRunning else { return }
        session.stopRunning()
    }

    public func startRecording(to destinationURL: URL) throws {
        guard isConfigured else { throw CameraCaptureError.cameraUnavailable }
        guard !movieOutput.isRecording, activeDestination == nil else {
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
        activeDestination = destinationURL
        recordingDelegate.begin(expectedURL: destinationURL)
        movieOutput.startRecording(to: destinationURL, recordingDelegate: recordingDelegate)
    }

    public func stopRecording() async throws -> URL {
        guard let destination = activeDestination else {
            throw CameraCaptureError.notRecording
        }
        defer { activeDestination = nil }
        do {
            return try await recordingDelegate.stop(output: movieOutput, expectedURL: destination)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    public func cancelRecording() async {
        guard let destination = activeDestination else { return }
        defer { activeDestination = nil }
        if movieOutput.isRecording {
            _ = try? await recordingDelegate.stop(output: movieOutput, expectedURL: destination)
        }
        try? FileManager.default.removeItem(at: destination)
    }

    private func requireAuthorization() async throws {
        let cameraAllowed = await authorization(for: .video)
        guard cameraAllowed else { throw CameraCaptureError.cameraPermissionDenied }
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
        guard session.canAddInput(cameraInput), session.canAddInput(microphoneInput) else {
            throw CameraCaptureError.cannotAddInput
        }
        session.addInput(cameraInput)
        session.addInput(microphoneInput)
        guard session.canAddOutput(movieOutput) else {
            throw CameraCaptureError.cannotAddOutput
        }
        session.addOutput(movieOutput)
    }
}

private final class MovieRecordingDelegate: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, any Error>?
    private var expectedURL: URL?
    private var completedResult: Result<URL, any Error>?

    func begin(expectedURL: URL) {
        lock.lock()
        self.expectedURL = expectedURL
        completedResult = nil
        lock.unlock()
    }

    func stop(output: AVCaptureMovieFileOutput, expectedURL: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            let completedResult = self.completedResult
            self.completedResult = nil
            if completedResult == nil {
                self.continuation = continuation
                self.expectedURL = expectedURL
            }
            lock.unlock()
            if let completedResult {
                continuation.resume(with: completedResult)
            } else if output.isRecording {
                output.stopRecording()
            }
        }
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
