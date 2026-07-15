import Foundation

public enum FiveQRoute: Hashable, Sendable {
    public static let universalLinkHost = "share.5q.io"

    case profile(UUID)
    case reel(UUID)
    case question(UUID)
    case creator(UUID?)
    case notifications
    case settings

    public init?(url: URL) {
        guard url.scheme == "fiveq" || url.scheme == "https" else { return nil }
        if url.scheme == "https" {
            guard url.host?.lowercased() == Self.universalLinkHost else { return nil }
        }

        let parts: [Substring]
        if url.scheme == "fiveq" {
            parts = [Substring(url.host ?? "")] + url.path.split(separator: "/")
        } else {
            parts = url.path.split(separator: "/")
        }
        guard let resource = parts.first else { return nil }

        switch resource {
        case "profiles", "profile":
            guard parts.count > 1, let id = UUID(uuidString: String(parts[1])) else { return nil }
            self = .profile(id)
        case "reels", "reel":
            guard parts.count > 1, let id = UUID(uuidString: String(parts[1])) else { return nil }
            self = .reel(id)
        case "questions", "question":
            guard parts.count > 1, let id = UUID(uuidString: String(parts[1])) else { return nil }
            self = .question(id)
        case "creator":
            self = .creator(parts.count > 1 ? UUID(uuidString: String(parts[1])) : nil)
        case "notifications": self = .notifications
        case "settings": self = .settings
        default: return nil
        }
    }
}
