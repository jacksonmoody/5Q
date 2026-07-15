import Foundation

public enum QuestionState: String, Codable, CaseIterable, Sendable {
    case pending
    case answered
    case declined
    case withdrawn
}

public struct Question: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let asker: ProfileSummary
    public let recipient: ProfileSummary
    public let text: String
    public let state: QuestionState
    public let sourceChapterID: UUID?
    public let reservedUntil: Date?
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: UUID,
        asker: ProfileSummary,
        recipient: ProfileSummary,
        text: String,
        state: QuestionState,
        sourceChapterID: UUID? = nil,
        reservedUntil: Date? = nil,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.asker = asker
        self.recipient = recipient
        self.text = text
        self.state = state
        self.sourceChapterID = sourceChapterID
        self.reservedUntil = reservedUntil
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, asker, recipient, text, state, reservedUntil, createdAt, updatedAt
        case sourceChapterID = "sourceChapterId"
    }
}

public struct QuestionInput: Codable, Equatable, Sendable {
    public let recipientID: UUID
    public let text: String
    public let sourceChapterID: UUID?

    public init(recipientID: UUID, text: String, sourceChapterID: UUID? = nil) {
        self.recipientID = recipientID
        self.text = text
        self.sourceChapterID = sourceChapterID
    }

    enum CodingKeys: String, CodingKey {
        case recipientID = "recipientId"
        case text
        case sourceChapterID = "sourceChapterId"
    }
}

public enum QuestionInbox: String, Codable, Sendable {
    case received
    case sent
}

public enum NotificationKind: String, Codable, Sendable {
    case follow
    case questionReceived
    case questionDeclined
    case questionWithdrawn
    case reelPublished
    case like
    case comment
}

public struct AppNotification: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let type: NotificationKind
    public let actor: ProfileSummary?
    public let questionID: UUID?
    public let reelID: UUID?
    public let chapterID: UUID?
    public let createdAt: Date
    public let readAt: Date?

    public init(
        id: UUID,
        type: NotificationKind,
        actor: ProfileSummary? = nil,
        questionID: UUID? = nil,
        reelID: UUID? = nil,
        chapterID: UUID? = nil,
        createdAt: Date,
        readAt: Date? = nil
    ) {
        self.id = id
        self.type = type
        self.actor = actor
        self.questionID = questionID
        self.reelID = reelID
        self.chapterID = chapterID
        self.createdAt = createdAt
        self.readAt = readAt
    }

    enum CodingKeys: String, CodingKey {
        case id, type, actor, createdAt, readAt
        case questionID = "questionId"
        case reelID = "reelId"
        case chapterID = "chapterId"
    }
}
