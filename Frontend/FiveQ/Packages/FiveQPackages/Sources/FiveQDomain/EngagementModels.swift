import Foundation

public enum FiveQEngagementLimits {
    public static let maximumCommentLength = 500

    /// PostgreSQL `char_length` counts Unicode code points rather than
    /// extended grapheme clusters or UTF-16 code units.
    public static func commentLength(_ value: String) -> Int {
        value.unicodeScalars.count
    }
}

public struct ReelLikeResult: Codable, Equatable, Sendable {
    public let reelID: UUID
    public let liked: Bool
    public let likeCount: Int

    public init(reelID: UUID, liked: Bool, likeCount: Int) {
        self.reelID = reelID
        self.liked = liked
        self.likeCount = likeCount
    }

    enum CodingKeys: String, CodingKey {
        case liked, likeCount
        case reelID = "reelId"
    }
}

public struct ReelViewResult: Codable, Equatable, Sendable {
    public let reelID: UUID
    public let uniqueViewCount: Int

    public init(reelID: UUID, uniqueViewCount: Int) {
        self.reelID = reelID
        self.uniqueViewCount = uniqueViewCount
    }

    enum CodingKeys: String, CodingKey {
        case uniqueViewCount
        case reelID = "reelId"
    }
}

public struct ReelShareResult: Codable, Equatable, Sendable {
    public let reelID: UUID
    public let shareCount: Int

    public init(reelID: UUID, shareCount: Int) {
        self.reelID = reelID
        self.shareCount = shareCount
    }

    enum CodingKeys: String, CodingKey {
        case shareCount
        case reelID = "reelId"
    }
}

public struct ReelComment: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let reelID: UUID
    public let author: ProfileSummary
    public let text: String
    public let createdAt: Date

    public init(
        id: UUID,
        reelID: UUID,
        author: ProfileSummary,
        text: String,
        createdAt: Date
    ) {
        self.id = id
        self.reelID = reelID
        self.author = author
        self.text = text
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, author, text, createdAt
        case reelID = "reelId"
    }
}
