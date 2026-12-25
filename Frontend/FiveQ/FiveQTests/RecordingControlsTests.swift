import FiveQMedia
import Foundation
import Testing
@testable import FiveQ

@MainActor
@Suite("Recording controls")
struct RecordingControlsTests {
    @Test("The iOS video start and stop cues release the recorder even when audio is unavailable")
    func systemVideoCues() async {
        #expect(RecordingCue.start.rawValue == 1117)
        #expect(RecordingCue.end.rawValue == 1118)
        for cue in [RecordingCue.start, .end] {
            let elapsed = await ContinuousClock().measure { await cue.play() }
            #expect(elapsed < .seconds(2))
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
            try await service.startRecording(to: url) {
                Issue.record("Feedback fired before the camera started")
            }
        }
        await #expect(throws: CameraCaptureError.notRecording) {
            _ = try await service.stopRecording()
        }
        let ended = await service.waitForRecordingEnd()
        #expect(!ended)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
