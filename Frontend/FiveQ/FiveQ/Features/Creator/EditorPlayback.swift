@preconcurrency import AVFoundation
import Combine
import FiveQDomain
import FiveQMedia
import Foundation
import Observation
import UIKit

@MainActor
@Observable
final class EditorPlayback: Identifiable {
    let player = AVPlayer()
    private(set) var time = 0
    private(set) var isPlaying = false
    private(set) var isPreparing = false
    private(set) var isMuted = false
    private(set) var message: String?

    @ObservationIgnored private var duration = 0
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var observations = Set<AnyCancellable>()

    func rebuild(recipe: EditRecipe, builder: MediaCompositionBuilder, at milliseconds: Int) async {
        guard !Task.isCancelled else { return }
        // Keep the paused frame on screen while the next composition is built.
        invalidate()
        let request = revision
        duration = recipe.renderedDurationMilliseconds
        time = clamped(milliseconds)
        if let warning = Self.durationWarning(for: duration) {
            // Older drafts can fill the whole allowance before the ending.
            // Keep the timeline available for trimming even without a valid movie.
            player.replaceCurrentItem(with: nil)
            isPreparing = false
            message = warning
            return
        }
        message = nil
        isPreparing = true
        do {
            try await Task.sleep(for: .milliseconds(60))
            guard revision == request else { return }
            let built = try await builder.build(recipe: recipe)
            try Task.checkCancellation()
            guard revision == request else { return }
            let item = AVPlayerItem(asset: built.composition)
            item.videoComposition = built.videoComposition
            item.audioMix = built.audioMix
            item.seekingWaitsForVideoCompositionRendering = true
            // Start the replacement at the current edit, avoiding a flash of
            // the opening title while AVPlayer prepares a later chapter.
            if time > 0 {
                seeking = true
                item.seek(to: frameTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.revision == request else { return }
                        self.seeking = false
                        self.checkFirstFrame()
                    }
                }
            }
            player.replaceCurrentItem(with: item)
            observe(item, request: request)
        } catch {
            guard revision == request else { return }
            isPreparing = false
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            message = (error as? LocalizedError)?.errorDescription ?? "The preview couldn’t be prepared."
        }
    }

    static func durationWarning(for milliseconds: Int) -> String? {
        let excess = milliseconds - FiveQLimits.maximumReelDurationMilliseconds
        guard excess > 0 else { return nil }
        // Round upward so the displayed trim always frees enough time.
        let seconds = Double((excess + 99) / 100) / 10
        return String(format: "Trim %.1fs to fit the five-minute limit, including the 5Q ending.", seconds)
    }

    func seek(to milliseconds: Int) {
        time = clamped(milliseconds)
        seekToPlayhead()
    }

    func toggleMute() {
        let muted = !isMuted
        if muted { player.isMuted = true }
        do {
            if isPlaying { try PlaybackAudioSession.prepare(muted: muted) }
            player.isMuted = muted
            isMuted = muted
        } catch {
            // A failed route change must never make a muted preview audible.
            player.isMuted = true
            isMuted = true
        }
    }

    func fullScreenPlayer(for item: AVPlayerItem) -> AVPlayer {
        let preview = AVPlayer(playerItem: item)
        preview.isMuted = isMuted
        return preview
    }

    // The system player has its own mute button. Keep the editor and the
    // active audio route in sync without changing the exported mix.
    func syncPreviewMute(from preview: AVPlayer, active: Bool) {
        let muted = preview.isMuted
        guard muted != isMuted else { return }
        do {
            if active { try PlaybackAudioSession.prepare(muted: muted) }
            isMuted = muted
        } catch {
            preview.isMuted = true
            isMuted = true
        }
        player.isMuted = isMuted
    }

    func toggle() {
        if isPlaying {
            pause()
            return
        }
        guard ready, !isPreparing else { return }
        do {
            try PlaybackAudioSession.prepare(muted: isMuted)
            message = nil
            isPlaying = true
            if time >= duration {
                seek(to: 0)
            } else if !seeking {
                player.play()
            }
        } catch {
            message = "Audio is unavailable. Check your output device and try again."
        }
    }

    func pause() {
        player.pause()
        guard isPlaying else { return }
        isPlaying = false
        PlaybackAudioSession.end()
    }

    func stop() {
        invalidate()
        player.replaceCurrentItem(with: nil)
        duration = 0
        time = 0
        isPreparing = false
        message = nil
    }

    private func invalidate() {
        revision &+= 1
        pause()
        observations.removeAll()
        player.currentItem?.cancelPendingSeeks()
        ready = false
        seeking = false
    }

    private func clamped(_ milliseconds: Int) -> Int {
        max(0, duration > 0 ? min(milliseconds, duration) : milliseconds)
    }

    private var frameTime: CMTime {
        // At the right edge, display the final frame instead of an empty image.
        let frame = min(time, max(0, duration - 1))
        return CMTime(value: CMTimeValue(frame), timescale: 1_000)
    }

    // Readiness and the initial seek can finish in either order. With rendered
    // seek timing enabled, only seek again if the latest target wasn't reached.
    private func checkFirstFrame() {
        guard ready, !seeking, isPreparing,
              let item = player.currentItem, item.status == .readyToPlay else { return }
        let position = item.currentTime()
        if time > 0, position.isNumeric, CMTimeCompare(position, frameTime) == 0 {
            isPreparing = false
        } else {
            // Zero starts without a pre-seek and still needs its first rendered frame.
            seekToPlayhead()
        }
    }

    // One exact seek at a time. Dragging updates the visible playhead immediately
    // and only the newest destination is rendered after an in-flight seek.
    private func seekToPlayhead() {
        guard ready, !seeking else { return }
        seeking = true
        player.pause()
        let request = revision
        let target = time
        player.seek(to: frameTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.revision == request else { return }
                self.seeking = false
                guard self.time == target else {
                    self.seekToPlayhead()
                    return
                }
                self.isPreparing = false
                guard finished else {
                    self.pause()
                    self.message = "The preview couldn’t move to this frame. Try scrubbing again."
                    return
                }
                self.message = nil
                if target == self.duration {
                    self.pause()
                } else if self.isPlaying {
                    self.player.play()
                }
            }
        }
    }

    private func observe(_ item: AVPlayerItem, request: Int) {
        item.publisher(for: \.status, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self, self.revision == request else { return }
                if status == .readyToPlay, !ready {
                    ready = true
                    checkFirstFrame()
                } else if status == .failed {
                    playbackFailed()
                }
            }.store(in: &observations)

        let token = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) {
            [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.revision == request, self.isPlaying, !self.seeking else { return }
                let current = self.player.currentTime()
                guard current.isNumeric else { return }
                self.time = self.clamped(Int((current.seconds * 1_000).rounded()))
            }
        }
        AnyCancellable { [player] in player.removeTimeObserver(token) }.store(in: &observations)

        let center = NotificationCenter.default
        center.publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.revision == request, !self.seeking, self.isPlaying,
                      self.player.currentTime().seconds * 1_000 >= Double(self.duration - 50) else { return }
                time = duration
                pause()
            }.store(in: &observations)

        center.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.revision == request else { return }
                playbackFailed()
            }.store(in: &observations)

        center.publisher(for: AVAudioSession.interruptionNotification)
            .merge(
                with: center.publisher(for: AVAudioSession.routeChangeNotification),
                center.publisher(for: UIApplication.willResignActiveNotification)
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, self.revision == request else { return }
                if note.name == AVAudioSession.interruptionNotification {
                    let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                    guard type == AVAudioSession.InterruptionType.began.rawValue else { return }
                } else if note.name == AVAudioSession.routeChangeNotification {
                    let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                    guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                }
                pause()
            }.store(in: &observations)
    }

    private func playbackFailed() {
        invalidate()
        isPreparing = false
        message = "The preview couldn’t play. Check your clips and music and try again."
    }

    isolated deinit {
        player.pause()
        if isPlaying { PlaybackAudioSession.end() }
    }
}
