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
    public let device: AVCaptureDevice
    public let canFlip: Bool

    init(session: AVCaptureSession, device: AVCaptureDevice) {
        self.session = session
        self.device = device
        canFlip = Self.otherCamera(for: device) != nil
    }

    fileprivate static func otherCamera(for device: AVCaptureDevice) -> AVCaptureDevice? {
        guard device.position == .front || device.position == .back else { return nil }
        let position: AVCaptureDevice.Position = device.position == .front ? .back : .front
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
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
    private var cameraInput: AVCaptureDeviceInput?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var activeDestination: URL?
    private var recordingEnd: AsyncStream<Void>?
    private var isFinishingRecording = false
    private var activeSessionOwnerID: UUID?
    #if os(iOS)
    private var previousHapticSetting: Bool?
    #endif

    public init() {}

    public func prepare(position: CameraPosition = .front) async throws -> CameraPreviewSource {
        guard AVCaptureDevice.default(for: .video) != nil else { throw CameraCaptureError.cameraUnavailable }
        try await requireAuthorization()
        if cameraInput == nil {
            try configure(position: position)
        }
        guard let cameraInput else { throw CameraCaptureError.cameraUnavailable }
        return CameraPreviewSource(session: session, device: cameraInput.device)
    }

    /// Keep the microphone, output and preview session connected while changing lenses.
    public func flipCamera(ownerID: UUID) throws -> CameraPreviewSource {
        guard activeSessionOwnerID == ownerID, session.isRunning, let current = cameraInput,
              let next = CameraPreviewSource.otherCamera(for: current.device) else {
            throw CameraCaptureError.cameraUnavailable
        }
        guard activeDestination == nil, !movieOutput.isRecording, !isFinishingRecording else {
            throw CameraCaptureError.alreadyRecording
        }
        let replacement = try AVCaptureDeviceInput(device: next)
        session.beginConfiguration()
        session.removeInput(current)
        guard session.canAddInput(replacement) else {
            session.addInput(current)
            session.commitConfiguration()
            throw CameraCaptureError.cannotAddInput
        }
        session.addInput(replacement)
        cameraInput = replacement
        rotation = AVCaptureDevice.RotationCoordinator(device: next, previewLayer: nil)
        session.commitConfiguration()
        return CameraPreviewSource(session: session, device: next)
    }

    public func startSession() {
        activeSessionOwnerID = nil
        startIfNeeded()
    }

    public func stopSession() async {
        activeSessionOwnerID = nil
        await cancelRecording()
        stopIfUnowned()
    }

    public func startSession(ownerID: UUID) {
        guard cameraInput != nil else { return }
        activeSessionOwnerID = ownerID
        startIfNeeded()
    }

    private func startIfNeeded() {
        guard cameraInput != nil, !session.isRunning else { return }
        #if os(iOS)
        let audio = AVAudioSession.sharedInstance()
        previousHapticSetting = audio.allowHapticsAndSystemSoundsDuringRecording
        try? audio.setCategory(.playAndRecord, mode: .videoRecording, options: [.defaultToSpeaker])
        try? audio.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try? audio.setActive(true)
        #endif
        session.startRunning()
    }

    public func stopSession(ownerID: UUID) async {
        guard activeSessionOwnerID == ownerID else { return }
        activeSessionOwnerID = nil
        await cancelRecording()
        stopIfUnowned()
    }

    private func stopIfUnowned() {
        guard activeSessionOwnerID == nil else { return }
        if session.isRunning { session.stopRunning() }
        #if os(iOS)
        let audio = AVAudioSession.sharedInstance()
        if let previousHapticSetting {
            try? audio.setAllowHapticsAndSystemSoundsDuringRecording(previousHapticSetting)
            self.previousHapticSetting = nil
        }
        if audio.category == .playAndRecord || audio.category == .record {
            try? audio.setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    public func startRecording(to destinationURL: URL) async throws {
        try await startRecording(to: destinationURL, startFeedback: nil)
    }

    public func startRecording(
        to destinationURL: URL,
        startFeedback: (@MainActor @Sendable () async -> Void)?
    ) async throws {
        guard cameraInput != nil, session.isRunning,
              let connection = movieOutput.connection(with: .video), connection.isActive else {
            throw CameraCaptureError.cameraUnavailable
        }
        guard movieOutput.connection(with: .audio)?.isActive == true else {
            throw CameraCaptureError.microphoneUnavailable
        }
        guard !isFinishingRecording, !movieOutput.isRecording, activeDestination == nil else {
            throw CameraCaptureError.alreadyRecording
        }
        guard !FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw CameraCaptureError.destinationExists
        }

        let angle = rotation?.videoRotationAngleForHorizonLevelCapture ?? 90
        if connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
        // Mirror the selfie preview only. Text in the saved movie must read normally.
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        #if os(iOS) || targetEnvironment(macCatalyst) || os(tvOS)
        if movieOutput.availableVideoCodecTypes.contains(.h264) {
            movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.h264], for: connection)
        }
        #endif
        activeDestination = destinationURL
        let (end, signal) = AsyncStream<Void>.makeStream()
        recordingEnd = end
        let started = await withCheckedContinuation { continuation in
            recordingDelegate.begin(
                expectedURL: destinationURL, pauseForCue: startFeedback != nil,
                start: continuation, end: signal
            )
            movieOutput.startRecording(to: destinationURL, recordingDelegate: recordingDelegate)
        }
        guard activeDestination == destinationURL else { throw CameraCaptureError.notRecording }
        guard started else {
            // A failed start can skip both the start and pause callbacks.
            // Collect the failure here so the next recording isn't blocked.
            _ = try await stopRecording()
            throw CameraCaptureError.recordingFailed
        }
        if let startFeedback, !recordingDelegate.hasFinished {
            await startFeedback()
            guard activeDestination == destinationURL else { throw CameraCaptureError.notRecording }
            if !recordingDelegate.hasFinished { movieOutput.resumeRecording() }
        }
    }

    /// Only an unclaimed finish (for example an interruption) needs the UI
    /// to collect the file. Stop and Back claim the recording themselves.
    public func waitForRecordingEnd() async -> Bool {
        guard let destination = activeDestination, let recordingEnd else { return false }
        var events = recordingEnd.makeAsyncIterator()
        _ = await events.next()
        return !Task.isCancelled && activeDestination == destination && recordingDelegate.hasFinished
    }

    public func stopRecording() async throws -> URL {
        guard let destination = activeDestination else {
            throw CameraCaptureError.notRecording
        }
        // Claim the recording before suspending so view teardown can't
        // replace the delegate's pending stop continuation.
        activeDestination = nil
        recordingEnd = nil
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
        recordingEnd = nil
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
        #if os(iOS)
        session.automaticallyConfiguresApplicationAudioSession = false
        #endif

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
        self.cameraInput = cameraInput
        rotation = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: nil)
    }
}

private final class MovieRecordingDelegate: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, any Error>?
    private var expectedURL: URL?
    private var didStart = false
    private var pauseForCue = false
    private var start: CheckedContinuation<Bool, Never>?
    private var end: AsyncStream<Void>.Continuation?
    private var completedResult: Result<URL, any Error>?

    var hasFinished: Bool {
        lock.withLock { completedResult != nil }
    }

    func begin(
        expectedURL: URL, pauseForCue: Bool,
        start: CheckedContinuation<Bool, Never>, end: AsyncStream<Void>.Continuation
    ) {
        lock.lock()
        self.expectedURL = expectedURL
        self.pauseForCue = pauseForCue
        self.start = start
        self.end = end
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
        let shouldPause = pauseForCue
        lock.unlock()
        if shouldStop {
            output.stopRecording()
        } else if shouldPause {
            // Start feedback only once the writer is active, with both video
            // and audio paused so the cue isn't part of the answer.
            output.pauseRecording()
        } else {
            acknowledgeStart()
        }
    }

    func fileOutput(
        _ output: AVCaptureFileOutput,
        didPauseRecordingTo fileURL: URL,
        from connections: [AVCaptureConnection]
    ) {
        acknowledgeStart()
    }

    private func acknowledgeStart() {
        let waiting = lock.withLock {
            defer { start = nil }
            return start
        }
        waiting?.resume(returning: true)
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
        let pendingStart = start
        start = nil
        let pendingEnd = end
        end = nil
        if continuation == nil { completedResult = result }
        self.continuation = nil
        lock.unlock()

        pendingEnd?.finish()
        // An automatic finish may beat the pause callback. Keep a valid
        // short take available for collection, but never play a late start cue.
        if let pendingStart {
            switch result {
            case .success: pendingStart.resume(returning: true)
            case .failure: pendingStart.resume(returning: false)
            }
        }
        continuation?.resume(with: result)
    }
}
