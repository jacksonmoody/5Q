import Foundation

public enum PublishAttemptState: String, Codable, CaseIterable, Sendable {
    case waitingForUpload
    case validating
    case succeeded
    case failed
    case canceled
    case expired
}

public struct PublishAttempt: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let state: PublishAttemptState
    public let chapters: [PublishChapterManifest]
    public let endCardDurationMilliseconds: Int?
    public let leaseExpiresAt: Date
    public let expectedByteLength: Int64?
    public let checksumSHA256: String?
    public let reelID: UUID?
    public let errorCode: String?
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: UUID,
        state: PublishAttemptState,
        chapters: [PublishChapterManifest],
        endCardDurationMilliseconds: Int? = nil,
        leaseExpiresAt: Date,
        expectedByteLength: Int64? = nil,
        checksumSHA256: String? = nil,
        reelID: UUID? = nil,
        errorCode: String? = nil,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.state = state
        self.chapters = chapters
        self.endCardDurationMilliseconds = endCardDurationMilliseconds
        self.leaseExpiresAt = leaseExpiresAt
        self.expectedByteLength = expectedByteLength
        self.checksumSHA256 = checksumSHA256
        self.reelID = reelID
        self.errorCode = errorCode
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, state, chapters, leaseExpiresAt, expectedByteLength, errorCode, createdAt, updatedAt
        case endCardDurationMilliseconds = "endCardDurationMs"
        case checksumSHA256 = "checksumSha256"
        case reelID = "reelId"
    }
}

public struct UploadInstruction: Codable, Equatable, Sendable {
    public let url: URL
    public let method: String
    public let expiresAt: Date
    public let requiredHeaders: [String: String]

    public init(
        url: URL,
        method: String = "PUT",
        expiresAt: Date,
        requiredHeaders: [String: String]
    ) {
        self.url = url
        self.method = method
        self.expiresAt = expiresAt
        self.requiredHeaders = requiredHeaders
    }
}

public struct PublishUploadResponse: Codable, Equatable, Sendable {
    public let attempt: PublishAttempt
    public let upload: UploadInstruction

    public init(attempt: PublishAttempt, upload: UploadInstruction) {
        self.attempt = attempt
        self.upload = upload
    }
}

public struct ReelChapter: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let position: Int
    public let questionID: UUID
    public let questionText: String
    public let asker: ProfileSummary
    public let timelineStartMilliseconds: Int
    public let titleDurationMilliseconds: Int
    public let answerDurationMilliseconds: Int
    public let transitionDurationMilliseconds: Int
    public let totalDurationMilliseconds: Int
    public let theme: TitleCardTheme
    public let transition: ChapterTransition
    public let transitionAccentColor: TransitionAccentColor
    public let musicTrackID: UUID?
    public let coverFrameMilliseconds: Int?

    public init(
        id: UUID,
        position: Int,
        questionID: UUID,
        questionText: String,
        asker: ProfileSummary,
        timelineStartMilliseconds: Int,
        titleDurationMilliseconds: Int,
        answerDurationMilliseconds: Int,
        transitionDurationMilliseconds: Int,
        totalDurationMilliseconds: Int,
        theme: TitleCardTheme,
        transition: ChapterTransition,
        transitionAccentColor: TransitionAccentColor,
        musicTrackID: UUID? = nil,
        coverFrameMilliseconds: Int? = nil
    ) {
        self.id = id
        self.position = position
        self.questionID = questionID
        self.questionText = questionText
        self.asker = asker
        self.timelineStartMilliseconds = timelineStartMilliseconds
        self.titleDurationMilliseconds = titleDurationMilliseconds
        self.answerDurationMilliseconds = answerDurationMilliseconds
        self.transitionDurationMilliseconds = transitionDurationMilliseconds
        self.totalDurationMilliseconds = totalDurationMilliseconds
        self.theme = theme
        self.transition = transition
        self.transitionAccentColor = transitionAccentColor
        self.musicTrackID = musicTrackID
        self.coverFrameMilliseconds = coverFrameMilliseconds
    }

    enum CodingKeys: String, CodingKey {
        case id, position, questionText, asker, theme, transition, transitionAccentColor
        case questionID = "questionId"
        case timelineStartMilliseconds = "timelineStartMs"
        case titleDurationMilliseconds = "titleDurationMs"
        case answerDurationMilliseconds = "answerDurationMs"
        case transitionDurationMilliseconds = "transitionDurationMs"
        case totalDurationMilliseconds = "totalDurationMs"
        case musicTrackID = "musicTrackId"
        case coverFrameMilliseconds = "coverFrameMs"
    }
}

public struct ReelMedia: Codable, Hashable, Sendable {
    public let url: URL
    public let durationMilliseconds: Int
    public let coverFrameMilliseconds: Int

    public init(
        url: URL,
        durationMilliseconds: Int,
        coverFrameMilliseconds: Int
    ) {
        self.url = url
        self.durationMilliseconds = durationMilliseconds
        self.coverFrameMilliseconds = coverFrameMilliseconds
    }

    enum CodingKeys: String, CodingKey {
        case url
        case durationMilliseconds = "durationMs"
        case coverFrameMilliseconds = "coverFrameMs"
    }
}

public struct Reel: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let author: ProfileSummary
    public let chapters: [ReelChapter]
    public let media: ReelMedia
    public let likeCount: Int
    public let commentCount: Int
    public let uniqueViewCount: Int
    public let shareCount: Int
    public let viewerHasLiked: Bool
    public let publishedAt: Date

    public init(
        id: UUID,
        author: ProfileSummary,
        chapters: [ReelChapter],
        media: ReelMedia,
        likeCount: Int,
        commentCount: Int,
        uniqueViewCount: Int,
        shareCount: Int,
        viewerHasLiked: Bool,
        publishedAt: Date
    ) {
        self.id = id
        self.author = author
        self.chapters = chapters
        self.media = media
        self.likeCount = likeCount
        self.commentCount = commentCount
        self.uniqueViewCount = uniqueViewCount
        self.shareCount = shareCount
        self.viewerHasLiked = viewerHasLiked
        self.publishedAt = publishedAt
    }

    public var shareURL: URL {
        URL(string: "https://share.5q.io/reels/\(id.uuidString.lowercased())")!
    }

    public func updatingEngagement(
        likeCount: Int? = nil,
        commentCount: Int? = nil,
        uniqueViewCount: Int? = nil,
        shareCount: Int? = nil,
        viewerHasLiked: Bool? = nil
    ) -> Reel {
        Reel(
            id: id,
            author: author,
            chapters: chapters,
            media: media,
            likeCount: likeCount ?? self.likeCount,
            commentCount: commentCount ?? self.commentCount,
            uniqueViewCount: uniqueViewCount ?? self.uniqueViewCount,
            shareCount: shareCount ?? self.shareCount,
            viewerHasLiked: viewerHasLiked ?? self.viewerHasLiked,
            publishedAt: publishedAt
        )
    }
}

public struct PlaybackCookie: Codable, Hashable, Sendable {
    public let name: String
    public let value: String
    public let domain: String
    public let path: String
    public let expiresAt: Date
    public let secure: Bool
    public let httpOnly: Bool
}

public struct PlaybackSession: Codable, Hashable, Sendable {
    public let reelID: UUID
    public let mediaURL: URL
    public let expiresAt: Date
    public let cookies: [PlaybackCookie]

    public init(reelID: UUID, mediaURL: URL, expiresAt: Date, cookies: [PlaybackCookie]) {
        self.reelID = reelID
        self.mediaURL = mediaURL
        self.expiresAt = expiresAt
        self.cookies = cookies
    }

    enum CodingKeys: String, CodingKey {
        case expiresAt, cookies
        case reelID = "reelId"
        case mediaURL = "mediaUrl"
    }
}
