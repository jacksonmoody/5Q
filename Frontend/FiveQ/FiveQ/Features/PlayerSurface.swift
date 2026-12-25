@preconcurrency import AVFoundation
import SwiftUI

/// The timeline and published videos draw frames directly, without AVKit controls.
struct PlayerSurface: UIViewRepresentable {
    class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var video: AVPlayerLayer { layer as! AVPlayerLayer }
    }
    let player: AVPlayer
    var gravity: AVLayerVideoGravity = .resizeAspect

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.video.videoGravity = gravity
        view.video.player = player
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        if view.video.videoGravity != gravity { view.video.videoGravity = gravity }
        if view.video.player !== player { view.video.player = player }
    }

    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        view.video.player = nil
    }
}
