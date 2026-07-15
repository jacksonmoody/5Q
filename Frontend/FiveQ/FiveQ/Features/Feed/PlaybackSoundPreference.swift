import Foundation
import Observation

@MainActor
@Observable
final class PlaybackSoundPreference {
    static let storageKey = "feed.playback.isMuted"

    private let defaults: UserDefaults
    var isMuted: Bool {
        didSet {
            defaults.set(isMuted, forKey: Self.storageKey)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Self.storageKey) == nil {
            isMuted = true
        } else {
            isMuted = defaults.bool(forKey: Self.storageKey)
        }
    }

    func toggle() {
        isMuted.toggle()
    }
}
