import FiveQDomain
import Foundation

public actor InMemoryAuthRepository: AuthRepository {
    public init() {}

    public func signUp(email: String, password: String) async throws -> SignUpResult {
        SignUpResult(userID: UUID().uuidString, confirmed: false)
    }

    public func confirmSignUp(email: String, code: String) async throws {}
    public func resendConfirmationCode(email: String) async throws {}

    public func signIn(email: String, password: String) async throws -> AuthTokens {
        tokens(refreshToken: "preview-refresh")
    }

    public func refresh(refreshToken: String) async throws -> AuthTokens {
        tokens(refreshToken: "preview-refresh-rotated")
    }

    public func beginPasswordReset(email: String) async throws {}
    public func confirmPasswordReset(email: String, code: String, newPassword: String) async throws {}
    public func revoke(refreshToken: String) async throws {}

    private func tokens(refreshToken: String) -> AuthTokens {
        AuthTokens(
            accessToken: "preview-access",
            idToken: "preview-id",
            refreshToken: refreshToken,
            expiresAt: .now.addingTimeInterval(3_600)
        )
    }
}

public actor InMemoryFiveQRepository: FiveQRepository {
    private var current: Profile?
    private var profiles: [UUID: Profile]
    private var questions: [UUID: Question]
    private var reelsByID: [UUID: Reel]
    private var commentsByReel: [UUID: [ReelComment]] = [:]
    private var attempts: [UUID: PublishAttempt] = [:]
    private var following: Set<UUID> = []
    private var viewedReels: Set<UUID> = []
    private var likeResultsByKey: [UUID: PreviewLikeMutation] = [:]
    private var commentsByKey: [UUID: PreviewCommentMutation] = [:]
    private var shareResultsByKey: [UUID: PreviewShareMutation] = [:]

    public init(includeCurrentProfile: Bool = true, previewMovie: URL? = nil) {
        let memberID = UUID(uuidString: "28AF2E44-2AFD-4D42-8B76-31A72186953B")!
        let friendID = UUID(uuidString: "64D1FA3B-701A-4A92-B8A4-3BCB73A4B157")!
        let member = Profile(
            id: memberID,
            handle: "fiveq_member",
            displayName: "FiveQ Member",
            bio: "Answering one good question at a time.",
            contactNameDiscoverable: true,
            followingCount: includeCurrentProfile ? 1 : 0
        )
        let friend = Profile(
            id: friendID,
            handle: "camera_friend",
            displayName: "Camera Friend",
            bio: "Ask me about filmmaking.",
            contactNameDiscoverable: true,
            followerCount: 1
        )
        current = includeCurrentProfile ? member : nil
        profiles = [memberID: member, friendID: friend]
        following = includeCurrentProfile ? [friendID] : []
        let question = Question(
            id: UUID(uuidString: "6AD606D3-F175-4CE1-84DC-C3AD8F0348C1")!,
            asker: friend.summary,
            recipient: member.summary,
            text: "What makes a question worth answering?",
            state: .pending,
            createdAt: .now.addingTimeInterval(-600),
            updatedAt: .now.addingTimeInterval(-600)
        )
        questions = [question.id: question]

        let reelID = UUID(uuidString: "9CB3DF4B-10AA-4711-97A8-A94F064AE95A")!
        let chapter = ReelChapter(
            id: UUID(uuidString: "03703D6A-6D4E-4EE4-8508-EE261A364D99")!,
            position: 1,
            questionID: question.id,
            questionText: question.text,
            asker: friend.summary,
            timelineStartMilliseconds: 0,
            titleDurationMilliseconds: 3_000,
            answerDurationMilliseconds: 12_000,
            transitionDurationMilliseconds: 0,
            totalDurationMilliseconds: 15_000,
            theme: .light,
            transition: .cut,
            transitionAccentColor: .fiveQBlue
        )
        var chapters = [chapter]
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-fiveq-multiple-questions") {
            chapters.append(ReelChapter(
                id: UUID(), position: 2, questionID: UUID(),
                questionText: "Where did you film this?",
                asker: ProfileSummary(id: UUID(), handle: "noah", displayName: "Noah"),
                timelineStartMilliseconds: chapter.totalDurationMilliseconds,
                titleDurationMilliseconds: 3_000, answerDurationMilliseconds: 6_000,
                transitionDurationMilliseconds: 0, totalDurationMilliseconds: 9_000,
                theme: .light, transition: .cut, transitionAccentColor: .fiveQBlue
            ))
        }
        #endif
        let reel = Reel(
            id: reelID,
            author: member.summary,
            chapters: chapters,
            media: ReelMedia(
                url: previewMovie ?? URL(string: "https://media.example.com/reels/preview.mp4")!,
                durationMilliseconds: chapters.reduce(0) { $0 + $1.totalDurationMilliseconds },
                coverFrameMilliseconds: 4_000
            ),
            likeCount: 12,
            commentCount: 1,
            uniqueViewCount: 84,
            shareCount: 3,
            viewerHasLiked: false,
            publishedAt: .now.addingTimeInterval(-3_600)
        )
        reelsByID = includeCurrentProfile ? [reelID: reel] : [:]
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-fiveq-test-publish") {
            // The fixture is the answer to the inbox question. It must not be
            // visible through either the feed or the profile before validation.
            testPublication = reelsByID.removeValue(forKey: reelID)
        }
        if includeCurrentProfile, ProcessInfo.processInfo.arguments.contains("-fiveq-paged-feed") {
            let nextID = UUID(uuidString: "8E55BE01-82D2-4F01-8259-21DE66B0D87F")!
            let prompts = [
                "What time of day do you like to film?",
                "How did you find this spot?",
                "What did you use to record it?",
                "How long did you wait for that sunset?",
                "Where would you like to go next?"
            ]
            let segment = reel.media.durationMilliseconds / prompts.count
            let answers = prompts.enumerated().map { offset, text in
                ReelChapter(
                    id: UUID(), position: offset + 1, questionID: UUID(),
                    questionText: text, asker: member.summary,
                    timelineStartMilliseconds: offset * segment,
                    titleDurationMilliseconds: 2_500,
                    answerDurationMilliseconds: segment - 2_500,
                    transitionDurationMilliseconds: 0, totalDurationMilliseconds: segment,
                    theme: .light, transition: .cut, transitionAccentColor: .fiveQBlue
                )
            }
            reelsByID[nextID] = Reel(
                id: nextID, author: friend.summary, chapters: answers, media: reel.media,
                likeCount: 4, commentCount: 0, uniqueViewCount: 23, shareCount: 1,
                viewerHasLiked: true, publishedAt: reel.publishedAt.addingTimeInterval(-60)
            )
        }
        #endif
        commentsByReel[reelID] = [
            ReelComment(
                id: UUID(uuidString: "640E9CD8-6E98-4D24-8304-C684C43474AF")!,
                reelID: reelID,
                author: friend.summary,
                text: "The title card makes this answer feel so intentional.",
                createdAt: .now.addingTimeInterval(-1_800)
            ),
        ]
    }

    public func currentProfile() async throws -> Profile? { current }

    public func uploadAvatarJPEG(_ data: Data) async throws -> URL {
        guard !data.isEmpty else { throw PreviewRepositoryError.notFound }
        return URL(string: "https://media.example.com/avatars/preview/profile.jpg?v=preview")!
    }

    public func saveCurrentProfile(_ input: ProfileInput) async throws -> Profile {
        let profile = Profile(
            id: current?.id ?? UUID(),
            handle: input.handle,
            displayName: input.displayName,
            avatarURL: input.avatarURL,
            bio: input.bio,
            contactNameDiscoverable: input.contactNameDiscoverable,
            followerCount: current?.followerCount ?? 0,
            followingCount: current?.followingCount ?? 0,
            createdAt: current?.createdAt ?? .now
        )
        current = profile
        profiles[profile.id] = profile
        return profile
    }

    public func profile(id: UUID) async throws -> Profile {
        guard let profile = profiles[id] else { throw PreviewRepositoryError.notFound }
        return Profile(
            id: profile.id,
            handle: profile.handle,
            displayName: profile.displayName,
            avatarURL: profile.avatarURL,
            bio: profile.bio,
            contactNameDiscoverable: profile.contactNameDiscoverable,
            isFollowedByViewer: following.contains(profile.id),
            followerCount: profile.followerCount,
            followingCount: profile.followingCount,
            createdAt: profile.createdAt
        )
    }

    public func search(query: String, cursor: String?, limit: Int) async throws -> CursorPage<ProfileSummary> {
        let normalized = query.lowercased()
        let matches = profiles.values
            .filter { normalized.isEmpty || $0.handle.lowercased().contains(normalized) || $0.displayName.lowercased().contains(normalized) }
            .prefix(limit)
            .map(\.summary)
        return CursorPage(items: Array(matches), nextCursor: nil)
    }

    public func following(cursor: String?, limit: Int) async throws -> CursorPage<ProfileSummary> {
        let matches = following.compactMap { profiles[$0]?.summary }.prefix(limit)
        return CursorPage(items: Array(matches), nextCursor: nil)
    }

    public func followers(
        profileID: UUID,
        cursor: String?,
        limit: Int
    ) async throws -> CursorPage<ProfileSummary> {
        guard profiles[profileID] != nil else { throw PreviewRepositoryError.notFound }
        let matches: [ProfileSummary]
        if let current, following.contains(profileID) {
            matches = [current.summary]
        } else {
            matches = []
        }
        return CursorPage(items: Array(matches.prefix(limit)), nextCursor: nil)
    }

    public func following(
        profileID: UUID,
        cursor: String?,
        limit: Int
    ) async throws -> CursorPage<ProfileSummary> {
        guard profiles[profileID] != nil else { throw PreviewRepositoryError.notFound }
        guard profileID == current?.id else {
            return CursorPage(items: [], nextCursor: nil)
        }
        let matches = following.compactMap { profiles[$0]?.summary }.prefix(limit)
        return CursorPage(items: Array(matches), nextCursor: nil)
    }

    public func setFollowing(profileID: UUID, following: Bool) async throws -> FollowResult {
        if following { self.following.insert(profileID) } else { self.following.remove(profileID) }
        return FollowResult(profileID: profileID, following: following)
    }

    public func matchContacts(nameHashes: [String]) async throws -> CursorPage<ProfileSummary> {
        let requested = Set(nameHashes)
        let matches = profiles.values.filter { profile in
            guard profile.id != current?.id, let hash = ContactNameHasher.hash(profile.displayName) else {
                return false
            }
            return requested.contains(hash)
        }
        .sorted { $0.handle.lowercased() < $1.handle.lowercased() }
        return CursorPage(items: matches.prefix(200).map(\.summary), nextCursor: nil)
    }

    public func registerDevice(_ input: DeviceInstallationInput) async throws {}
    public func removeDevice(deviceID: String) async throws {}

    public func send(_ input: QuestionInput, idempotencyKey: UUID) async throws -> Question {
        guard let asker = current, let recipient = profiles[input.recipientID] else {
            throw PreviewRepositoryError.notFound
        }
        let question = Question(
            id: UUID(),
            asker: asker.summary,
            recipient: recipient.summary,
            text: input.text,
            state: .pending,
            sourceChapterID: input.sourceChapterID,
            createdAt: .now,
            updatedAt: .now
        )
        questions[question.id] = question
        return question
    }

    public func answerableQuestions(cursor: String?, limit: Int) async throws -> CursorPage<Question> {
        let profileID = current?.id
        let filtered = questions.values
            .filter {
                $0.recipient.id == profileID
                    && $0.state == .pending
                    && $0.reservedUntil.map { $0 <= .now } != false
            }
            .sorted { $0.createdAt > $1.createdAt }
        return CursorPage(items: Array(filtered.prefix(limit)), nextCursor: nil)
    }

    public func decline(id: UUID) async throws -> Question {
        try transitionQuestion(id: id, state: .declined)
    }

    public func reel(id: UUID) async throws -> Reel {
        guard let reel = reelsByID[id] else { throw PreviewRepositoryError.notFound }
        return reel
    }

    public func feed(cursor: String?, limit: Int) async throws -> CursorPage<Reel> {
        let items = reelsByID.values
            .sorted { $0.publishedAt > $1.publishedAt }
            .prefix(limit)
        return CursorPage(items: Array(items), nextCursor: nil)
    }

    public func reels(profileID: UUID, cursor: String?, limit: Int) async throws -> CursorPage<Reel> {
        let items = reelsByID.values
            .filter { $0.author.id == profileID }
            .sorted { $0.publishedAt > $1.publishedAt }
            .prefix(limit)
        return CursorPage(items: Array(items), nextCursor: nil)
    }
    public func playbackSession(reelID: UUID) async throws -> PlaybackSession {
        guard let movie = reelsByID[reelID]?.media.url, movie.isFileURL else {
            throw PreviewRepositoryError.notFound
        }
        return PlaybackSession(
            reelID: reelID, mediaURL: movie, expiresAt: .now.addingTimeInterval(3_600), cookies: []
        )
    }

    public func setLiked(
        reelID: UUID,
        liked: Bool,
        idempotencyKey: UUID
    ) async throws -> ReelLikeResult {
        if let replay = likeResultsByKey[idempotencyKey] {
            guard replay.reelID == reelID, replay.liked == liked else {
                throw PreviewRepositoryError.idempotencyConflict
            }
            return replay.result
        }
        guard let reel = reelsByID[reelID] else { throw PreviewRepositoryError.notFound }
        let countDelta = liked == reel.viewerHasLiked ? 0 : (liked ? 1 : -1)
        let updated = reel.updatingEngagement(
            likeCount: max(0, reel.likeCount + countDelta),
            viewerHasLiked: liked
        )
        reelsByID[reelID] = updated
        let result = ReelLikeResult(
            reelID: reelID,
            liked: liked,
            likeCount: updated.likeCount
        )
        likeResultsByKey[idempotencyKey] = PreviewLikeMutation(
            reelID: reelID,
            liked: liked,
            result: result
        )
        return result
    }

    public func comments(
        reelID: UUID,
        cursor: String?,
        limit: Int
    ) async throws -> CursorPage<ReelComment> {
        let comments = (commentsByReel[reelID] ?? [])
            .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        return CursorPage(items: Array(comments.prefix(limit)), nextCursor: nil)
    }

    public func addComment(
        reelID: UUID,
        text: String,
        idempotencyKey: UUID
    ) async throws -> ReelComment {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let replay = commentsByKey[idempotencyKey] {
            guard replay.reelID == reelID, replay.text == trimmed else {
                throw PreviewRepositoryError.idempotencyConflict
            }
            return replay.comment
        }
        guard let author = current, let reel = reelsByID[reelID] else {
            throw PreviewRepositoryError.notFound
        }
        let comment = ReelComment(
            id: UUID(),
            reelID: reelID,
            author: author.summary,
            text: trimmed,
            createdAt: .now
        )
        commentsByReel[reelID, default: []].append(comment)
        commentsByKey[idempotencyKey] = PreviewCommentMutation(
            reelID: reelID,
            text: trimmed,
            comment: comment
        )
        reelsByID[reelID] = reel.updatingEngagement(commentCount: reel.commentCount + 1)
        return comment
    }

    public func recordView(reelID: UUID) async throws -> ReelViewResult {
        guard let reel = reelsByID[reelID] else { throw PreviewRepositoryError.notFound }
        let inserted = viewedReels.insert(reelID).inserted
        let updated = reel.updatingEngagement(
            uniqueViewCount: reel.uniqueViewCount + (inserted ? 1 : 0)
        )
        reelsByID[reelID] = updated
        return ReelViewResult(reelID: reelID, uniqueViewCount: updated.uniqueViewCount)
    }

    public func recordShare(
        reelID: UUID,
        idempotencyKey: UUID
    ) async throws -> ReelShareResult {
        if let replay = shareResultsByKey[idempotencyKey] {
            guard replay.reelID == reelID else {
                throw PreviewRepositoryError.idempotencyConflict
            }
            return replay.result
        }
        guard let reel = reelsByID[reelID] else { throw PreviewRepositoryError.notFound }
        let updated = reel.updatingEngagement(shareCount: reel.shareCount + 1)
        reelsByID[reelID] = updated
        let result = ReelShareResult(reelID: reelID, shareCount: updated.shareCount)
        shareResultsByKey[idempotencyKey] = PreviewShareMutation(
            reelID: reelID,
            result: result
        )
        return result
    }

    public func createAttempt(chapters: [PublishChapterManifest], idempotencyKey: UUID) async throws -> PublishAttempt {
        let attempt = PublishAttempt(
            id: UUID(),
            state: .waitingForUpload,
            chapters: chapters,
            endCardDurationMilliseconds: FiveQLimits.endCardDurationMilliseconds,
            leaseExpiresAt: .now.addingTimeInterval(3_600),
            createdAt: .now,
            updatedAt: .now
        )
        attempts[attempt.id] = attempt
        return attempt
    }

    public func attempt(id: UUID) async throws -> PublishAttempt {
        guard let attempt = attempts[id] else { throw PreviewRepositoryError.notFound }
        #if DEBUG && targetEnvironment(simulator)
        if attempt.state == .validating, let gate = testPublicationGate,
           FileManager.default.fileExists(atPath: gate) {
            return finishTestUpload(attempt)
        }
        #endif
        return attempt
    }

    public func renewAttempt(id: UUID) async throws -> PublishAttempt { try await attempt(id: id) }
    public func retryAttempt(id: UUID) async throws -> PublishAttempt {
        let attempt = try await attempt(id: id)
        #if DEBUG && targetEnvironment(simulator)
        if attempt.state == .failed, ProcessInfo.processInfo.arguments.contains("-fiveq-test-publish") {
            return setTestState(.waitingForUpload, for: attempt)
        }
        #endif
        return attempt
    }
    public func cancelAttempt(id: UUID) async throws -> PublishAttempt { try await attempt(id: id) }

    #if DEBUG && targetEnvironment(simulator)
    private var failNextTestUpload = ProcessInfo.processInfo.arguments.contains("-fiveq-test-publish-failure")
    private var testPublication: Reel?
    private let testPublicationGate = ProcessInfo.processInfo.environment["FIVEQ_TEST_PUBLISH_GATE"]

    /// Expose the test result through the same attempt polling used after a real upload.
    public func completeTestUpload(attemptID: UUID) {
        guard ProcessInfo.processInfo.arguments.contains("-fiveq-test-publish"),
              let attempt = attempts[attemptID], attempt.state == .waitingForUpload else { return }
        if testPublicationGate != nil {
            _ = setTestState(.validating, for: attempt)
        } else {
            _ = finishTestUpload(attempt)
        }
    }

    private func finishTestUpload(_ attempt: PublishAttempt) -> PublishAttempt {
        if failNextTestUpload {
            failNextTestUpload = false
            return setTestState(.failed, for: attempt)
        }
        if let reel = testPublication { reelsByID[reel.id] = reel }
        for chapter in attempt.chapters where questions[chapter.questionID]?.state == .pending {
            _ = try? transitionQuestion(id: chapter.questionID, state: .answered)
        }
        return setTestState(.succeeded, for: attempt)
    }

    private func setTestState(_ state: PublishAttemptState, for attempt: PublishAttempt) -> PublishAttempt {
        let updated = PublishAttempt(
            id: attempt.id, state: state, chapters: attempt.chapters,
            endCardDurationMilliseconds: attempt.endCardDurationMilliseconds,
            leaseExpiresAt: attempt.leaseExpiresAt,
            expectedByteLength: attempt.expectedByteLength, checksumSHA256: attempt.checksumSHA256,
            reelID: state == .succeeded ? testPublication?.id : nil,
            errorCode: state == .failed ? "validation_failed" : nil,
            createdAt: attempt.createdAt, updatedAt: .now
        )
        attempts[attempt.id] = updated
        return updated
    }
    #endif

    public func createUpload(attemptID: UUID, byteLength: Int64, checksumSHA256: String) async throws -> PublishUploadResponse {
        let attempt = try await attempt(id: attemptID)
        return PublishUploadResponse(
            attempt: attempt,
            upload: UploadInstruction(
                url: URL(string: "https://uploads.fiveq.invalid/preview.mp4")!,
                expiresAt: .now.addingTimeInterval(900),
                requiredHeaders: [
                    "content-type": "video/mp4",
                    "content-length": String(byteLength),
                    "x-amz-server-side-encryption": "AES256",
                    "x-amz-checksum-sha256": Self.base64Checksum(fromHex: checksumSHA256) ?? "",
                    "if-none-match": "*",
                ]
            )
        )
    }

    private static func base64Checksum(fromHex hex: String) -> String? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index ..< next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return Data(bytes).base64EncodedString()
    }

    private func transitionQuestion(id: UUID, state: QuestionState) throws -> Question {
        guard let existing = questions[id] else { throw PreviewRepositoryError.notFound }
        let updated = Question(
            id: existing.id,
            asker: existing.asker,
            recipient: existing.recipient,
            text: existing.text,
            state: state,
            sourceChapterID: existing.sourceChapterID,
            reservedUntil: nil,
            createdAt: existing.createdAt,
            updatedAt: .now
        )
        questions[id] = updated
        return updated
    }
}

public enum PreviewRepositoryError: Error, Equatable, Sendable {
    case notFound
    case idempotencyConflict
}

private struct PreviewLikeMutation: Sendable {
    let reelID: UUID
    let liked: Bool
    let result: ReelLikeResult
}

private struct PreviewCommentMutation: Sendable {
    let reelID: UUID
    let text: String
    let comment: ReelComment
}

private struct PreviewShareMutation: Sendable {
    let reelID: UUID
    let result: ReelShareResult
}
