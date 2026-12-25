@preconcurrency import AVFoundation
import FiveQMedia
import Foundation
import Testing
@testable import FiveQ

@MainActor
@Suite("Recording controls")
struct RecordingControlsTests {
    @Test("The two recording cues are distinct, short audio resources in the app")
    func bundledCues() throws {
        let start = try #require(RecordingCue.start.url)
        let end = try #require(RecordingCue.end.url)
        let startData = try Data(contentsOf: start)
        let endData = try Data(contentsOf: end)
        #expect(startData != endData)
        for url in [start, end] {
            let file = try AVAudioFile(forReading: url)
            let seconds = Double(file.length) / file.processingFormat.sampleRate
            #expect(seconds > 0 && seconds < 1)
        }
    }

    @Test("An inactive capture session cannot flip, start feedback or produce an answer")
    func inactiveCamera() async {
        let service = CameraCaptureService()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        await #expect(throws: CameraCaptureError.cameraUnavailable) {
            _ = try await service.flipCamera(ownerID: UUID())
        }
        await #expect(throws: CameraCaptureError.cameraUnavailable) {
            try await service.startRecording(to: url, limitMilliseconds: 1_000) {
                Issue.record("Feedback fired before the camera started")
            }
        }
        await #expect(throws: CameraCaptureError.notRecording) {
            _ = try await service.stopRecording()
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
