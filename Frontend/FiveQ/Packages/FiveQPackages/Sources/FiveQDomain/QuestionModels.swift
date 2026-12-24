import Foundation

public enum QuestionState: String, Codable, CaseIterable, Sendable {
    case pending
    case answered
    case declined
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

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(recipientID.uuidString.lowercased(), forKey: .recipientID)
        try fields.encode(text, forKey: .text)
        try fields.encodeIfPresent(sourceChapterID?.uuidString.lowercased(), forKey: .sourceChapterID)
    }
}
