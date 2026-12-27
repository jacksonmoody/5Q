@preconcurrency import AVFoundation
import FiveQDesign
import FiveQDomain
import FiveQMedia
import SwiftUI

/// Owner-only data. A pending video has no public URL, view count or
/// engagement actions and never goes into the feed or the API's reel list.
@MainActor
struct PendingProfileVideo: Identifiable {
    let job: PublishJobRecord
    let recipe: EditRecipe
    let publisher: PublishCoordinator
    var id: UUID { job.id }

    func matches(_ reel: Reel) -> Bool {
        guard reel.author.id == job.ownerProfileID else { return false }
        if let id = job.publishedReelID { return id == reel.id }
        // A manual refresh may see the post before the next status poll.
        // The same questions cannot be published in two different videos.
        return !recipe.chapters.isEmpty && recipe.chapters.map(\.questionID) == reel.chapters.map(\.questionID)
    }

    func makeItem() async throws -> AVPlayerItem {
        try await publisher.waitForPreview(of: job)
        let store = publisher.persistence
        guard let owner = store.ownerProfileID, job.ownerProfileID == owner else {
            throw CancellationError()
        }
        // Recovered uploads already have an immutable, inspected movie.
        // Never open the append-only writer's unfinished file.
        if let path = job.renderedRelativePath {
            let url = store.mediaRoot.appendingPathComponent(path).standardizedFileURL
            let expected = store.mediaRoot.appending(path: "renders/\(job.id.uuidString.lowercased()).mp4")
            if url.path == expected.standardizedFileURL.path, FileManager.default.fileExists(atPath: url.path) {
                return AVPlayerItem(url: url)
            }
        }
        let built = try await publisher.localPreview(for: recipe)
        try Task.checkCancellation()
        guard store.ownerProfileID == owner else { throw CancellationError() }
        let item = AVPlayerItem(asset: built.composition)
        item.videoComposition = built.videoComposition
        item.audioMix = built.audioMix
        item.seekingWaitsForVideoCompositionRendering = true
        return item
    }
}

@MainActor
struct ProfileUploads {
    private(set) var pending: [PendingProfileVideo] = []
    private(set) var published: [UUID: PublishJobRecord] = [:]

    mutating func refresh(owner: UUID?, dependencies: AppDependencies, reels: [Reel]) {
        let store = dependencies.persistence
        guard let owner, owner == store.ownerProfileID else {
            self = ProfileUploads()
            return
        }
        guard let jobs = try? store.publishJobs() else { return }
        let updates = store.publications
        let visible = Set(reels.filter { $0.author.id == owner }.map(\.id))
        var confirmed: [UUID: PublishJobRecord] = [:]
        var local: [PendingProfileVideo] = []
        for job in jobs {
            if job.stage == .succeeded, let id = job.publishedReelID {
                confirmed[id] = job
                if visible.contains(id) { updates.receivedProfileVideo(for: job.id) }
            }
            guard job.isInProgress || updates.awaitingProfile.contains(job.id),
                  let recipe = try? store.recipe(forPublication: job), !recipe.chapters.isEmpty else { continue }
            let publisher = updates.publisher(for: job) ?? PublishCoordinator(dependencies: dependencies, job: job)
            local.append(PendingProfileVideo(job: job, recipe: recipe, publisher: publisher))
        }
        pending = local.sorted { $0.job.createdAt > $1.job.createdAt }
        published = confirmed
    }

    func visible(excluding reels: [Reel]) -> [PendingProfileVideo] {
        pending.filter { entry in
            (entry.job.isInProgress || entry.job.stage == .succeeded) && !reels.contains(where: entry.matches)
        }
    }
}

struct PendingProfilePlayer: View {
    let video: PendingProfileVideo
    let sound: PlaybackSoundPreference
    @State private var player: AVPlayer?
    @State private var loop: VideoLoop?
    @State private var wantsPlayback = true
    @State private var failed = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if failed || player?.currentItem?.status == .failed {
                Text("Preview unavailable").foregroundStyle(.white)
            } else if let player {
                PublishedVideo(
                    player: player, togglePlayback: {
                        wantsPlayback.toggle()
                        updatePlayback()
                    },
                    gravity: .resizeAspect, identifier: "me.pendingPreview"
                )
                .ignoresSafeArea()
            } else {
                ProgressView().tint(.white)
            }
            VStack {
                HStack {
                    if video.job.isInProgress { PrivatePublicationLabel() }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").frame(width: 34, height: 34)
                    }
                    .accessibilityIdentifier("me.closePendingPreview")
                    .accessibilityLabel("Close video")
                }
                Spacer()
                HStack {
                    Spacer()
                    Button {
                        sound.toggle()
                        updatePlayback()
                    } label: {
                        Image(systemName: sound.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .frame(width: 34, height: 34)
                    }
                    .accessibilityLabel(sound.isMuted ? "Unmute Video" : "Mute Video")
                }
            }
            .padding(FiveQSpacing.medium)
            .buttonStyle(.glass)
            .foregroundStyle(.white)
        }
        .statusBarHidden()
        .task(id: video.id) {
            do {
                let item = try await video.makeItem()
                try Task.checkCancellation()
                let local = AVPlayer(playerItem: item)
                player = local
                loop = VideoLoop(player: local)
                updatePlayback()
            } catch is CancellationError {
                if !Task.isCancelled { dismiss() }
            } catch {
                failed = true
            }
        }
        .onChange(of: phase) { _, _ in updatePlayback() }
        .onChange(of: video.job.stage, initial: true) { _, stage in
            if stage == .failed || stage == .canceled { dismiss() }
        }
        .onDisappear {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            loop = nil
            PlaybackAudioSession.end()
        }
    }

    private func updatePlayback() {
        guard let player else { return }
        player.isMuted = sound.isMuted
        guard wantsPlayback, phase == .active else { player.pause(); return }
        do { try PlaybackAudioSession.prepare(muted: sound.isMuted) }
        catch { player.isMuted = true }
        player.play()
    }
}

struct PrivatePublicationLabel: View {
    var body: some View {
        Label("Publishing", systemImage: "lock.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.black.opacity(0.58), in: .capsule)
    }
}
