import AVFoundation
import Combine
import FiveQDesign
import FiveQDomain
import FiveQMedia
import Foundation
import Observation
import SwiftUI

struct CreatorMusicSection: View {
    @Binding var selection: MusicSelection?
    let applyToAll: ((MusicSelection?) -> Void)?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isChoosing = false
    @State private var isConfirmingApply = false

    private var selectedTrack: BundledMusicTrack? {
        guard let selection, selection.source == .bundled else { return nil }
        return BundledMusicLibrary.shared.track(id: selection.trackID)
    }

    var body: some View {
        Section("Background Music") {
            if BundledMusicLibrary.shared.tracks.isEmpty {
                Text("Music is unavailable in this version of 5Q.")
                    .foregroundStyle(FiveQColor.secondary)
            } else {
                Button {
                    isChoosing = true
                } label: {
                    HStack {
                        if let track = selectedTrack {
                            TrackLabel(track: track)
                            Spacer()
                            if !dynamicTypeSize.isAccessibilitySize {
                                Text("Change").font(.subheadline)
                            }
                        } else {
                            Label(selection == nil ? "Choose Music" : "Replace Missing Track", systemImage: "music.note.list")
                            Spacer()
                        }
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(FiveQColor.action)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the music library to preview or choose a track.")
                .accessibilityIdentifier("creator.music.choose")
                .sheet(isPresented: $isChoosing) {
                    MusicLibraryView(selectedID: selectedTrack?.id) { track in
                        guard selectedTrack?.id != track.id else { return }
                        selection = track.selection(replacing: selection)
                    }
                }
            }

            if selectedTrack != nil {
                level("Music during answers", \.musicVolume, identifier: "creator.music.level")
                level("Original Audio", \.originalAudioVolume, identifier: "creator.music.original")
                if let applyToAll {
                    Button {
                        isConfirmingApply = true
                    } label: {
                        Label("Apply Mix to All Answers", systemImage: "square.stack")
                    }
                    .accessibilityIdentifier("creator.music.applyAll")
                    .sheet(isPresented: $isConfirmingApply) {
                        EditorConfirmation(
                            title: "Use this mix for every answer?",
                            message: "This replaces the music and volume settings on your other answers.",
                            action: "Apply to All Answers"
                        ) {
                            applyToAll(selection)
                        }
                    }
                }
            }
            if selection != nil {
                Button("Remove Music", role: .destructive) { selection = nil }
                    .accessibilityIdentifier("creator.music.remove")
            }
        }
        .fiveQListRow()
    }

    private func level(
        _ title: String, _ key: WritableKeyPath<MusicSelection, Double>, identifier: String
    ) -> some View {
        let volume = Binding<Double>(
            get: { selection?[keyPath: key] ?? 0 },
            set: { value in
                guard var mix = selection else { return }
                mix[keyPath: key] = value
                selection = mix
            }
        )
        let percentage = volume.wrappedValue.formatted(.percent.precision(.fractionLength(0)))
        return VStack(spacing: FiveQSpacing.small) {
            HStack {
                Text(title)
                Spacer()
                Text(percentage)
                    .monospacedDigit()
                    .foregroundStyle(FiveQColor.secondary)
            }
            .font(.subheadline)
            .accessibilityHidden(true)
            Slider(value: volume, in: 0 ... 1, step: 0.01)
                .accessibilityLabel(title)
                .accessibilityValue(percentage)
                .accessibilityIdentifier(identifier)
        }
    }
}

private struct TrackLabel: View {
    let track: BundledMusicTrack

    var body: some View {
        VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
            Text(track.title)
                .font(.body.weight(.medium))
                .foregroundStyle(FiveQColor.ink)
            Text(track.genre)
                .font(.subheadline)
                .foregroundStyle(FiveQColor.secondary)
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct MusicLibraryView: View {
    let selectedID: UUID?
    let choose: (BundledMusicTrack) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var audition = MusicAudition()
    @State private var genre: String?
    private let tracks = BundledMusicLibrary.shared.tracks

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView(.horizontal) {
                    HStack(spacing: FiveQSpacing.small) {
                        genreButton(nil)
                        ForEach(Set(tracks.map(\.genre)).sorted(), id: \.self) { genreButton($0) }
                    }
                    .padding(.horizontal, FiveQSpacing.medium)
                }
                .scrollIndicators(.hidden)
                .padding(.top, FiveQSpacing.medium)
                .padding(.bottom, FiveQSpacing.xSmall)
                List(tracks.filter { genre == nil || $0.genre == genre }) { track in
                    row(track)
                        .fiveQListRow(emphasis: audition.preview.trackID == track.id)
                }
                .id(genre)
                .contentMargins(.top, FiveQSpacing.small, for: .scrollContent)
            }
            .fiveQScreenBackground()
            .navigationTitle("Music Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        audition.stop()
                        dismiss()
                    }
                }
            }
            .alert("Couldn’t Play Track", isPresented: $audition.failed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Try again or choose another track.")
            }
        }
        .fiveQHorizontalControls()
        .presentationBackground(FiveQColor.canvas)
        .onDisappear { audition.stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { audition.stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: RunLoop.main)) { _ in
            audition.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: RunLoop.main)) { note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                audition.stop()
            }
        }
    }

    private func genreButton(_ name: String?) -> some View {
        let selected = genre == name
        return Button {
            guard !selected else { return }
            audition.stop()
            genre = name
        } label: {
            Text(name ?? "All")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? FiveQColor.onAction : FiveQColor.ink)
                .padding(.horizontal, FiveQSpacing.medium)
                .padding(.vertical, FiveQSpacing.small)
                .background(selected ? FiveQColor.action : FiveQColor.surface, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("music.genre.\(name ?? "all")")
    }

    private func row(_ track: BundledMusicTrack) -> some View {
        let preview = audition.preview
        let playing = preview == .playing(track.id)
        let selected = selectedID == track.id
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: FiveQSpacing.small))
            : AnyLayout(HStackLayout(spacing: FiveQSpacing.small))
        return layout {
            Button {
                audition.toggle(track)
            } label: {
                HStack(spacing: FiveQSpacing.medium) {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .foregroundStyle(playing ? FiveQColor.onAction : FiveQColor.action)
                        .frame(width: 44, height: 44)
                        .background(playing ? FiveQColor.action : FiveQColor.action.opacity(0.12), in: Circle())
                    TrackLabel(track: track)
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(FiveQColor.action)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(preview.actionLabel(for: track))
            .accessibilityValue(track.genre)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityHint(selected || preview.trackID == track.id ? "" : "Preview to reveal the Add button.")
            .accessibilityIdentifier("music.play.\(track.id.uuidString.lowercased())")

            if preview.canAdd(track.id, selectedID: selectedID) {
                Button {
                    guard audition.preview.canAdd(track.id, selectedID: selectedID) else { return }
                    audition.stop()
                    choose(track)
                    dismiss()
                } label: {
                    Text("Add")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(FiveQColor.onAction)
                        .padding(.horizontal, FiveQSpacing.medium)
                        .padding(.vertical, FiveQSpacing.small)
                        .background(FiveQColor.action, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityLabel("Add \(track.title)")
                .accessibilityIdentifier("music.choose.\(track.id.uuidString.lowercased())")
            }
        }
    }
}

nonisolated enum MusicPreview: Equatable {
    case idle
    case playing(UUID)
    case paused(UUID)
    case finished(UUID)

    var trackID: UUID? {
        switch self {
        case .idle: nil
        case let .playing(id), let .paused(id), let .finished(id): id
        }
    }

    func canAdd(_ id: UUID, selectedID: UUID?) -> Bool {
        id == trackID && id != selectedID
    }

    func actionLabel(for track: BundledMusicTrack) -> String {
        guard trackID == track.id else { return "Preview \(track.title)" }
        switch self {
        case .playing: return "Pause \(track.title)"
        case .paused: return "Resume \(track.title)"
        case .finished: return "Replay \(track.title)"
        case .idle: return "Preview \(track.title)"
        }
    }
}

@MainActor
@Observable
private final class MusicAudition {
    private let player = AVPlayer()
    @ObservationIgnored private var observations = Set<AnyCancellable>()
    private var currentID: UUID?
    private(set) var preview = MusicPreview.idle
    var failed = false

    func toggle(_ track: BundledMusicTrack) {
        if currentID == track.id, preview != .paused(track.id) {
            if preview == .playing(track.id) {
                player.pause()
                preview = .paused(track.id)
                PlaybackAudioSession.end()
            } else {
                stop()
            }
            return
        }

        if currentID != track.id {
            stop()
            let item = AVPlayerItem(url: track.url)
            currentID = track.id
            player.replaceCurrentItem(with: item)
            observe(item, id: track.id)
        }
        do {
            try PlaybackAudioSession.prepare(muted: false)
            player.play()
        } catch {
            stop()
            failed = true
        }
    }

    private func observe(_ item: AVPlayerItem, id: UUID) {
        // A stale notification from the previous track must never expose Add.
        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self, player.currentItem === item,
                      state == .playing, player.timeControlStatus == .playing else { return }
                preview = .playing(id)
            }.store(in: &observations)

        let center = NotificationCenter.default
        let failure = center.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .map { _ in true }
        let finished = center.publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            .map { _ in false }
        item.publisher(for: \.status)
            .filter { $0 == .failed }
            .map { _ in true }
            .merge(with: failure, finished)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] didFail in
                guard let self, player.currentItem === item else { return }
                stop()
                if didFail { failed = true } else { preview = .finished(id) }
            }.store(in: &observations)
    }

    func stop() {
        observations.removeAll()
        player.pause()
        player.replaceCurrentItem(with: nil)
        if currentID != nil { PlaybackAudioSession.end() }
        currentID = nil
        preview = .idle
    }
}
