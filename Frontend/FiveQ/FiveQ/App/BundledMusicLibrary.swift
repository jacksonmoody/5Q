import FiveQDomain
import FiveQMedia
import Foundation

nonisolated struct BundledMusicTrack: Identifiable, Hashable, Sendable {
    let id: UUID
    let title: String
    let genre: String
    let url: URL

    func selection(replacing previous: MusicSelection?) -> MusicSelection {
        var next = MusicSelection(trackID: id, source: .bundled)
        guard let previous else { return next }
        if previous.source == .bundled, previous.trackID == id { return previous }
        next.musicVolume = previous.musicVolume
        next.originalAudioVolume = previous.originalAudioVolume
        return next
    }
}

nonisolated struct BundledMusicLibrary: MusicAssetResolving {
    private struct Entry: Decodable, Sendable {
        let id: UUID
        let title: String
        let genre: String
        let file: String
    }

    enum LibraryError: LocalizedError {
        case trackUnavailable

        var errorDescription: String? {
            "A music track is unavailable. Choose another track or remove the music from that answer."
        }
    }

    static let shared = BundledMusicLibrary(bundle: .main)

    let tracks: [BundledMusicTrack]

    private init(bundle: Bundle) {
        let catalog = bundle.url(forResource: "music-catalog", withExtension: "json")
            ?? bundle.url(forResource: "music-catalog", withExtension: "json", subdirectory: "Music")
        tracks = catalog.flatMap { try? Self(catalogURL: $0).tracks } ?? []
    }

    init(catalogURL: URL) throws {
        let entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: catalogURL))
        let folder = catalogURL.deletingLastPathComponent()
        var ids = Set<UUID>()
        var files = Set<String>()
        tracks = entries.compactMap { entry in
            let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let genre = entry.genre.trimmingCharacters(in: .whitespacesAndNewlines)
            let file = entry.file
            guard !title.isEmpty, !genre.isEmpty, !file.hasPrefix("."),
                  !file.contains("/"), !file.contains("\\"), file.lowercased().hasSuffix(".m4a"),
                  !ids.contains(entry.id), !files.contains(file.lowercased()) else { return nil }
            let url = folder.appending(path: file)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { return nil }
            ids.insert(entry.id)
            files.insert(file.lowercased())
            return BundledMusicTrack(id: entry.id, title: title, genre: genre, url: url)
        }
    }

    func track(id: UUID) -> BundledMusicTrack? {
        tracks.first { $0.id == id }
    }

    func url(forTrackID trackID: UUID) async throws -> URL {
        guard let track = track(id: trackID) else { throw LibraryError.trackUnavailable }
        return track.url
    }
}
