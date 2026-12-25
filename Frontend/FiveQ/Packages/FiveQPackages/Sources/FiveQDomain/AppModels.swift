import Foundation

public struct ProfileSummary: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let handle: String
    public let displayName: String
    public let avatarURL: URL?

    public init(
        id: UUID,
        handle: String,
        displayName: String,
        avatarURL: URL? = nil
    ) {
        self.id = id
        self.handle = handle
        self.displayName = displayName
        self.avatarURL = avatarURL
    }

    enum CodingKeys: String, CodingKey {
        case id, handle, displayName
        case avatarURL = "avatarUrl"
    }
}

public enum FiveQLimits {
    public static let maximumQuestionsPerReel = 5
    public static let maximumQuestionLength = 180
    /// Publishing counts the entire rendered video, including its end card.
    public static let maximumReelDurationMilliseconds = 600_000
    public static let endCardDurationMilliseconds = 2_000
    public static let minimumTitleCardDurationMilliseconds = 2_500
    public static let maximumTitleCardDurationMilliseconds = 5_000
    public static let minimumTransitionDurationMilliseconds = 100
    public static let maximumTransitionDurationMilliseconds = 2_000
    public static let transitionDurationStepMilliseconds = 100
    public static let defaultTransitionDurationMilliseconds = 300
    public static let maximumUploadBytes: Int64 = 500 * 1_024 * 1_024
}

public struct CursorPage<Element: Codable & Sendable>: Codable, Sendable {
    public let items: [Element]
    public let nextCursor: String?

    public init(items: [Element], nextCursor: String?) {
        self.items = items
        self.nextCursor = nextCursor
    }
}

extension CursorPage: Equatable where Element: Equatable {}

public struct EmptyResponse: Codable, Equatable, Sendable {
    public init() {}
}
