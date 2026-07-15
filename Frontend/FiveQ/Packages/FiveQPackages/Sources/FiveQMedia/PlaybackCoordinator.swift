@preconcurrency import AVFoundation
import Foundation
import FiveQDomain

public enum PlaybackObservationBootstrap {
    /// Must be called once during app launch, before constructing any
    /// `AVPlayer` or `AVPlayerItem` anywhere in the process.
    @available(iOS 26.0, macOS 26.0, *)
    public static func enable() {
        AVPlayer.isObservationEnabled = true
    }

    public static var isEnabled: Bool {
        if #available(iOS 26.0, macOS 26.0, *) {
            return AVPlayer.isObservationEnabled
        }
        return true
    }
}

public enum PlaybackAssetError: Error, Equatable, Sendable {
    case insecureMediaURL
    case expiredSession
    case invalidCookieNames
    case duplicateCookieName(String)
    case emptyCookieValue(String)
    case insecureCookie(String)
    case expiredCookie(String)
    case cookieOutlivesSession(String)
    case cookieDomainDoesNotMatch(String)
    case cookiePathDoesNotMatch(String)
    case cannotCreateCookie(String)
}

extension PlaybackAssetError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .insecureMediaURL:
            "Playback media must use HTTPS."
        case .expiredSession:
            "The playback session has expired."
        case .invalidCookieNames:
            "The playback session must contain exactly the three CloudFront signed cookies."
        case let .duplicateCookieName(name):
            "The playback session repeats cookie \(name)."
        case let .emptyCookieValue(name):
            "Playback cookie \(name) is empty."
        case let .insecureCookie(name):
            "Playback cookie \(name) is not marked Secure and HttpOnly."
        case let .expiredCookie(name):
            "Playback cookie \(name) has expired."
        case let .cookieOutlivesSession(name):
            "Playback cookie \(name) outlives its authenticated playback session."
        case let .cookieDomainDoesNotMatch(name):
            "Playback cookie \(name) is not scoped to the media host."
        case let .cookiePathDoesNotMatch(name):
            "Playback cookie \(name) is not scoped to the media path."
        case let .cannotCreateCookie(name):
            "Foundation rejected playback cookie \(name)."
        }
    }
}

public enum PlaybackAssetFactory {
    public static let requiredCookieNames: Set<String> = [
        "CloudFront-Policy",
        "CloudFront-Signature",
        "CloudFront-Key-Pair-Id",
    ]

    public static func makeAsset(
        session: PlaybackSession,
        now: Date = .now
    ) throws -> AVURLAsset {
        guard session.mediaURL.scheme?.lowercased() == "https",
              let host = session.mediaURL.host?.lowercased()
        else {
            throw PlaybackAssetError.insecureMediaURL
        }
        guard session.expiresAt > now else {
            throw PlaybackAssetError.expiredSession
        }

        let names = session.cookies.map(\.name)
        guard Set(names) == requiredCookieNames, names.count == requiredCookieNames.count else {
            throw PlaybackAssetError.invalidCookieNames
        }

        var seen: Set<String> = []
        let cookies: [HTTPCookie] = try session.cookies.map { cookie in
            guard seen.insert(cookie.name).inserted else {
                throw PlaybackAssetError.duplicateCookieName(cookie.name)
            }
            guard !cookie.value.isEmpty else {
                throw PlaybackAssetError.emptyCookieValue(cookie.name)
            }
            guard cookie.secure, cookie.httpOnly else {
                throw PlaybackAssetError.insecureCookie(cookie.name)
            }
            guard cookie.expiresAt > now else {
                throw PlaybackAssetError.expiredCookie(cookie.name)
            }
            guard cookie.expiresAt <= session.expiresAt else {
                throw PlaybackAssetError.cookieOutlivesSession(cookie.name)
            }

            let normalizedDomain = cookie.domain
                .lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard host == normalizedDomain || host.hasSuffix("." + normalizedDomain) else {
                throw PlaybackAssetError.cookieDomainDoesNotMatch(cookie.name)
            }
            guard cookie.path.hasPrefix("/"),
                  path(cookie.path, matches: session.mediaURL.path)
            else {
                throw PlaybackAssetError.cookiePathDoesNotMatch(cookie.name)
            }

            let properties: [HTTPCookiePropertyKey: Any] = [
                .name: cookie.name,
                .value: cookie.value,
                .domain: cookie.domain,
                .path: cookie.path,
                .secure: "TRUE",
                .expires: cookie.expiresAt,
                HTTPCookiePropertyKey("HttpOnly"): "TRUE",
            ]
            guard let result = HTTPCookie(properties: properties) else {
                throw PlaybackAssetError.cannotCreateCookie(cookie.name)
            }
            return result
        }

        return AVURLAsset(
            url: session.mediaURL,
            options: [AVURLAssetHTTPCookiesKey: cookies]
        )
    }

    private static func path(_ cookiePath: String, matches resourcePath: String) -> Bool {
        if cookiePath == "/" || resourcePath == cookiePath { return true }
        if cookiePath.hasSuffix("/") { return resourcePath.hasPrefix(cookiePath) }
        return resourcePath.hasPrefix(cookiePath + "/")
    }
}

public enum PlaybackCoordinatorError: Error, Equatable, Sendable {
    case observationNotEnabled
    case assetIsNotPlayable
}

public typealias ViewThresholdHandler = @MainActor @Sendable (URL) async -> Void
public typealias PlaybackFailureHandler = @MainActor @Sendable (URL) async -> Void
public typealias PlaybackPresentationGuard = @MainActor @Sendable () -> Bool

public struct ForegroundPlaybackThreshold: Sendable {
    public let requiredDuration: TimeInterval
    public let maximumTickInterval: TimeInterval
    public private(set) var accumulatedDuration: TimeInterval = 0
    public private(set) var didReachThreshold = false

    private var lastTick: Date?

    public init(
        requiredDuration: TimeInterval = 3,
        maximumTickInterval: TimeInterval = 0.75
    ) {
        self.requiredDuration = requiredDuration
        self.maximumTickInterval = maximumTickInterval
    }

    public mutating func recordTick(
        at now: Date,
        isForeground: Bool,
        isPlaying: Bool
    ) -> Bool {
        guard !didReachThreshold, isForeground, isPlaying else {
            lastTick = nil
            return false
        }

        if let lastTick {
            let interval = now.timeIntervalSince(lastTick)
            if interval > 0, interval <= maximumTickInterval {
                accumulatedDuration += interval
            }
        }
        lastTick = now

        guard accumulatedDuration >= requiredDuration else { return false }
        didReachThreshold = true
        return true
    }

    public mutating func pause() {
        lastTick = nil
    }

    public mutating func reset() {
        accumulatedDuration = 0
        didReachThreshold = false
        lastTick = nil
    }
}

/// Owns exactly one lazily-created player and at most one adjacent prewarmed
/// item. Foreground playback time is accumulated independently of media time,
/// so seeking past three seconds does not record a view.
@MainActor
public final class PlaybackCoordinator {
    public private(set) var activeURL: URL?
    public private(set) var prewarmedURL: URL?
    public private(set) var isMuted = true

    public var player: AVPlayer? { playerStorage }

    private var playerStorage: AVPlayer?
    private var prewarmedItem: AVPlayerItem?
    private var prewarmedSession: PlaybackSession?
    private var timeObserver: PlaybackTimeObserverToken?
    private var itemStatusObservation: NSKeyValueObservation?
    private var isForegroundPlayback = true
    private var viewThreshold = ForegroundPlaybackThreshold()
    private var currentViewThresholdHandler: ViewThresholdHandler?
    private var didReportPlaybackFailure = false
    private var currentFailureHandler: PlaybackFailureHandler?

    public init() {}

    public func present(
        session: PlaybackSession,
        autoplay: Bool = true,
        now: Date = .now,
        onViewThreshold: ViewThresholdHandler? = nil,
        onFailure: PlaybackFailureHandler? = nil,
        shouldPresent: PlaybackPresentationGuard? = nil
    ) async throws {
        try requireObservationBootstrap()

        let item: AVPlayerItem
        if prewarmedSession == session, let prewarmedItem {
            item = prewarmedItem
        } else {
            let asset = try PlaybackAssetFactory.makeAsset(session: session, now: now)
            guard try await asset.load(.isPlayable) else {
                throw PlaybackCoordinatorError.assetIsNotPlayable
            }
            item = AVPlayerItem(asset: asset)
        }

        guard shouldPresent?() ?? true else {
            throw CancellationError()
        }

        let player = makePlayerIfNeeded()
        player.replaceCurrentItem(with: item)
        activeURL = session.mediaURL
        currentViewThresholdHandler = onViewThreshold
        currentFailureHandler = onFailure
        observePlaybackFailure(on: item)
        prewarmedItem = nil
        prewarmedSession = nil
        prewarmedURL = nil
        viewThreshold.reset()
        didReportPlaybackFailure = false
        if autoplay { player.play() }
    }

    public func prewarmAdjacent(
        session: PlaybackSession,
        now: Date = .now,
        shouldPrewarm: PlaybackPresentationGuard? = nil
    ) async throws {
        try requireObservationBootstrap()
        guard session.mediaURL != activeURL else {
            prewarmedItem = nil
            prewarmedSession = nil
            prewarmedURL = nil
            return
        }
        let asset = try PlaybackAssetFactory.makeAsset(session: session, now: now)
        guard try await asset.load(.isPlayable) else {
            throw PlaybackCoordinatorError.assetIsNotPlayable
        }
        guard shouldPrewarm?() ?? true else {
            throw CancellationError()
        }
        prewarmedItem = AVPlayerItem(asset: asset)
        prewarmedSession = session
        prewarmedURL = session.mediaURL
    }

    public func play() {
        playerStorage?.play()
    }

    public func pause() {
        playerStorage?.pause()
        viewThreshold.pause()
    }

    public func setMuted(_ muted: Bool) {
        isMuted = muted
        playerStorage?.isMuted = muted
    }

    public func setForegroundPlayback(_ isForeground: Bool) {
        isForegroundPlayback = isForeground
        if !isForeground { viewThreshold.pause() }
    }

    public func reset() {
        playerStorage?.pause()
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        playerStorage?.replaceCurrentItem(with: nil)
        activeURL = nil
        currentViewThresholdHandler = nil
        currentFailureHandler = nil
        prewarmedItem = nil
        prewarmedSession = nil
        prewarmedURL = nil
        viewThreshold.reset()
        didReportPlaybackFailure = false
    }

    private func observePlaybackFailure(on item: AVPlayerItem) {
        itemStatusObservation?.invalidate()
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) {
            [weak self] _, change in
            guard change.newValue == .failed else { return }
            Task { @MainActor [weak self] in
                guard let self,
                      !didReportPlaybackFailure,
                      let activeURL
                else { return }
                didReportPlaybackFailure = true
                if let currentFailureHandler {
                    await currentFailureHandler(activeURL)
                }
            }
        }
    }

    private func requireObservationBootstrap() throws {
        guard PlaybackObservationBootstrap.isEnabled else {
            throw PlaybackCoordinatorError.observationNotEnabled
        }
    }

    private func makePlayerIfNeeded() -> AVPlayer {
        if let playerStorage { return playerStorage }
        let player = AVPlayer()
        player.isMuted = isMuted
        playerStorage = player
        timeObserver = PlaybackTimeObserverToken(
            player.addPeriodicTimeObserver(
                forInterval: CMTime(value: 1, timescale: 4),
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.recordPlaybackTick()
                }
            }
        )
        return player
    }

    private func recordPlaybackTick(now: Date = .now) {
        let isPlaying = (playerStorage?.rate ?? 0) > 0
        guard viewThreshold.recordTick(
            at: now,
            isForeground: isForegroundPlayback,
            isPlaying: isPlaying
        ), let activeURL else { return }
        if let currentViewThresholdHandler {
            Task { @MainActor in
                await currentViewThresholdHandler(activeURL)
            }
        }
    }

    deinit {
        itemStatusObservation?.invalidate()
        if let timeObserver, let playerStorage {
            playerStorage.removeTimeObserver(timeObserver.value)
        }
    }
}

private final class PlaybackTimeObserverToken: @unchecked Sendable {
    let value: Any

    init(_ value: Any) {
        self.value = value
    }
}
