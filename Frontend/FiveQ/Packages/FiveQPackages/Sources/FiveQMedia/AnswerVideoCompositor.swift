@preconcurrency import AVFoundation
import CoreImage
import Foundation

/// Only the selected answer is decoded, including when scrubbing backwards.
final class AnswerVideoInstruction: NSObject, AVVideoCompositionInstructionProtocol, Sendable {
    let trackID: CMPersistentTrackID
    let timeRange: CMTimeRange
    let render: @Sendable (CIImage, Int) -> CIImage
    let enablePostProcessing = false
    let containsTweening: Bool
    let passthroughTrackID: CMPersistentTrackID
    var requiredSourceTrackIDs: [NSValue]? { [NSNumber(value: trackID)] }

    init(
        trackID: CMPersistentTrackID,
        timeRange: CMTimeRange,
        containsTweening: Bool,
        passthrough: Bool,
        render: @escaping @Sendable (CIImage, Int) -> CIImage
    ) {
        self.trackID = trackID
        self.timeRange = timeRange
        self.containsTweening = containsTweening
        self.passthroughTrackID = passthrough ? trackID : kCMPersistentTrackID_Invalid
        self.render = render
    }
}

/// AVPlayer, cover extraction and export share the same frame renderer.
final class AnswerVideoCompositor: NSObject, AVVideoCompositing {
    private let context = CIContext(options: [.cacheIntermediates: false])
    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: [
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_32BGRA
        ]]
    }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        autoreleasepool {
            guard let instruction = request.videoCompositionInstruction as? AnswerVideoInstruction,
                  let source = request.sourceFrame(byTrackID: instruction.trackID),
                  let output = request.renderContext.newPixelBuffer() else {
                request.finish(with: MediaCompositionError.cannotCreateVideoComposition)
                return
            }
            let time = CMTimeConvertScale(request.compositionTime, timescale: 1_000, method: .roundTowardZero)
            let image = instruction.render(CIImage(cvPixelBuffer: source), Int(time.value))
            context.render(image, to: output)
            request.finish(withComposedVideoFrame: output)
        }
    }
}
