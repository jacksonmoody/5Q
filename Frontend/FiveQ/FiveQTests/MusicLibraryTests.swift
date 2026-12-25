import AVFoundation
import FiveQDomain
import Foundation
import Testing
@testable import FiveQ

@Test("Add follows the current preview and stays available through pause and completion")
func musicPreviewActions() {
    let track = BundledMusicTrack(id: UUID(), title: "New", genre: "Pop", url: URL(filePath: "/new.m4a"))
    let other = UUID()
    let idle = MusicPreview.idle
    #expect(!idle.canAdd(track.id, selectedID: nil))
    #expect(idle.actionLabel(for: track) == "Preview New")

    let states: [(MusicPreview, String)] = [
        (.playing(track.id), "Pause New"),
        (.paused(track.id), "Resume New"),
        (.finished(track.id), "Replay New")
    ]
    for (state, label) in states {
        #expect(state.actionLabel(for: track) == label)
        #expect(state.canAdd(track.id, selectedID: nil))
        #expect(state.canAdd(track.id, selectedID: other))
        #expect(!state.canAdd(track.id, selectedID: track.id))
        #expect(!state.canAdd(other, selectedID: nil))
    }

    let switched = MusicPreview.playing(other)
    #expect(!switched.canAdd(track.id, selectedID: nil))
    #expect(switched.actionLabel(for: track) == "Preview New")
}

@Test("Changing bundled tracks preserves both levels and resets only the previous track's cue")
func bundledSelection() {
    let track = BundledMusicTrack(id: UUID(), title: "New", genre: "Pop", url: URL(filePath: "/new.m4a"))
    let first = track.selection(replacing: nil)
    #expect(first == MusicSelection(trackID: track.id, source: .bundled))
    let prior = MusicSelection(
        trackID: UUID(), source: .bundled, cueMilliseconds: 600, musicVolume: 0.25, originalAudioVolume: 0.8
    )
    var next = track.selection(replacing: prior)
    #expect(next.trackID == track.id)
    #expect(next.source == .bundled)
    #expect(next.musicVolume == prior.musicVolume)
    #expect(next.originalAudioVolume == prior.originalAudioVolume)
    #expect(next.cueMilliseconds == 0)
    next.cueMilliseconds = 400
    #expect(track.selection(replacing: next) == next)
}

@Test("Each catalog entry resolves to a distinct bundled track with readable audio")
func bundledMusicResources() async throws {
    let catalog = try #require(
        Bundle.main.url(forResource: "music-catalog", withExtension: "json")
            ?? Bundle.main.url(forResource: "music-catalog", withExtension: "json", subdirectory: "Music")
    )
    let entries = try JSONDecoder().decode([[String: String]].self, from: Data(contentsOf: catalog))
    let library = BundledMusicLibrary.shared
    #expect(Set(library.tracks.map(\.genre)).count >= 5)
    #expect(library.tracks.count == entries.count)
    #expect(Set(library.tracks.map(\.id)).count == entries.count)
    #expect(Set(library.tracks.map(\.url)).count == entries.count)
    for (genre, tracks) in Dictionary(grouping: library.tracks, by: \.genre) {
        #expect(tracks.count >= 5, "\(genre) needs at least five songs")
    }
    for track in library.tracks {
        let url = try await library.url(forTrackID: track.id)
        #expect(url == track.url)
        let audio = try AVAudioFile(forReading: url)
        let samples = try #require(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 4096))
        try audio.read(into: samples)
        #expect(samples.frameLength > 0, "No audio in \(track.title)")
    }
}

@Test("A missing draft track never resolves to a different song")
func unavailableMusicTrack() async throws {
    let unknown = UUID()
    #expect(BundledMusicLibrary.shared.track(id: unknown) == nil)
    await #expect(throws: BundledMusicLibrary.LibraryError.trackUnavailable) {
        try await BundledMusicLibrary.shared.url(forTrackID: unknown)
    }
}

@Test("Catalog skips missing files, unsafe paths, blank labels and duplicates while keeping track order")
func musicCatalogValidation() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let folder = directory.appending(path: "Music")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let catalog = folder.appending(path: "music-catalog.json")
    let first = UUID()
    let second = UUID()
    func entry(_ file: String, id: UUID = UUID(), title: String = " Song ") -> [String: String] {
        ["id": id.uuidString, "title": title, "genre": " Pop ", "file": file]
    }
    let entries = [
        entry("missing.m4a", id: first),
        entry("first.m4a", id: first),
        entry("second.m4a", id: first),
        entry("first.m4a"),
        entry("../outside.m4a"),
        entry("empty.m4a"),
        entry("second.m4a", title: "   "),
        entry("second.m4a", id: second)
    ]
    try JSONEncoder().encode(entries).write(to: catalog)
    for path in ["Music/first.m4a", "Music/second.m4a", "outside.m4a"] {
        try Data([1]).write(to: directory.appending(path: path))
    }
    try Data().write(to: folder.appending(path: "empty.m4a"))
    let library = try BundledMusicLibrary(catalogURL: catalog)
    #expect(library.tracks.map(\.id) == [first, second])
    #expect(library.track(id: first)?.title == "Song")
    #expect(library.track(id: second)?.genre == "Pop")
    #expect(library.track(id: second)?.url.lastPathComponent == "second.m4a")
}
