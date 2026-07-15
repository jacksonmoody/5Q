import Foundation

public struct AuthTokens: Equatable, Sendable {
    public let accessToken: String
    public let idToken: String
    public let refreshToken: String
    public let expiresAt: Date

    public init(
        accessToken: String,
        idToken: String,
        refreshToken: String,
        expiresAt: Date
    ) {
        self.accessToken = accessToken
        self.idToken = idToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }
}

public struct SignUpResult: Equatable, Sendable {
    public let userID: String?
    public let confirmed: Bool

    public init(userID: String?, confirmed: Bool) {
        self.userID = userID
        self.confirmed = confirmed
    }
}

public protocol AuthRepository: Sendable {
    func signUp(email: String, password: String) async throws -> SignUpResult
    func confirmSignUp(email: String, code: String) async throws
    func resendConfirmationCode(email: String) async throws
    func signIn(email: String, password: String) async throws -> AuthTokens
    func refresh(refreshToken: String) async throws -> AuthTokens
    func beginPasswordReset(email: String) async throws
    func confirmPasswordReset(email: String, code: String, newPassword: String) async throws
    func revoke(refreshToken: String) async throws
}

public protocol ProfileRepository: Sendable {
    func currentProfile() async throws -> Profile?
    func uploadAvatarJPEG(_ data: Data) async throws -> URL
    func saveCurrentProfile(_ input: ProfileInput) async throws -> Profile
    func profile(id: UUID) async throws -> Profile
    func search(query: String, cursor: String?, limit: Int) async throws -> CursorPage<ProfileSummary>
    func following(cursor: String?, limit: Int) async throws -> CursorPage<ProfileSummary>
    func setFollowing(profileID: UUID, following: Bool) async throws -> FollowResult
    func matchContacts(nameHashes: [String]) async throws -> CursorPage<ProfileSummary>
    func registerDevice(_ input: DeviceInstallationInput) async throws
    func removeDevice(deviceID: String) async throws
}

public protocol QuestionRepository: Sendable {
    func send(_ input: QuestionInput, idempotencyKey: UUID) async throws -> Question
    func inbox(_ box: QuestionInbox, cursor: String?, limit: Int) async throws -> CursorPage<Question>
    func decline(id: UUID) async throws -> Question
    func withdraw(id: UUID) async throws -> Question
}

public protocol NotificationRepository: Sendable {
    func notifications(cursor: String?, limit: Int) async throws -> CursorPage<AppNotification>
}

public protocol ReelRepository: Sendable {
    func reel(id: UUID) async throws -> Reel
    func feed(cursor: String?, limit: Int) async throws -> CursorPage<Reel>
    func reels(profileID: UUID, cursor: String?, limit: Int) async throws -> CursorPage<Reel>
    func playbackSession(reelID: UUID) async throws -> PlaybackSession
}

public protocol EngagementRepository: Sendable {
    func setLiked(
        reelID: UUID,
        liked: Bool,
        idempotencyKey: UUID
    ) async throws -> ReelLikeResult
    func comments(
        reelID: UUID,
        cursor: String?,
        limit: Int
    ) async throws -> CursorPage<ReelComment>
    func addComment(
        reelID: UUID,
        text: String,
        idempotencyKey: UUID
    ) async throws -> ReelComment
    func recordView(reelID: UUID) async throws -> ReelViewResult
    func recordShare(
        reelID: UUID,
        idempotencyKey: UUID
    ) async throws -> ReelShareResult
}

public protocol PublishRepository: Sendable {
    func createAttempt(chapters: [PublishChapterManifest], idempotencyKey: UUID) async throws -> PublishAttempt
    func attempt(id: UUID) async throws -> PublishAttempt
    func renewAttempt(id: UUID) async throws -> PublishAttempt
    func retryAttempt(id: UUID) async throws -> PublishAttempt
    func cancelAttempt(id: UUID) async throws -> PublishAttempt
    func createUpload(
        attemptID: UUID,
        byteLength: Int64,
        checksumSHA256: String
    ) async throws -> PublishUploadResponse
}

/// The repository boundary assembled by the app. Feature models continue to
/// depend on the narrower capability protocols above.
public protocol FiveQRepository:
    ProfileRepository,
    QuestionRepository,
    NotificationRepository,
    ReelRepository,
    EngagementRepository,
    PublishRepository
{}
