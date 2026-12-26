import CryptoKit
import FiveQDomain
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Match PostgreSQL UUID text and the case-sensitive published media paths,
// including older servers that scope playback cookies to the request UUID.
private extension UUID {
    var apiString: String { uuidString.lowercased() }
}

public enum ProfileImageUploadError: Error, Equatable, Sendable {
    case emptyImage
    case imageTooLarge
    case invalidInstruction
    case uploadRejected(Int)
}

public enum DeviceRegistrationError: Error, Equatable, Sendable {
    case unavailable
}

public actor RESTRepository: FiveQRepository {
    private let api: any APIClient
    private let uploadSession: URLSession

    public init(api: any APIClient, uploadSession: URLSession = .shared) {
        self.api = api
        self.uploadSession = uploadSession
    }

    public func currentProfile() async throws -> Profile? {
        do {
            return try await api.send(APIRequest<Profile>(method: .get, path: "/me"))
        } catch APITransportError.api(let statusCode, _) where statusCode == 404 {
            return nil
        }
    }

    public func uploadAvatarJPEG(_ data: Data) async throws -> URL {
        guard !data.isEmpty else { throw ProfileImageUploadError.emptyImage }
        guard data.count <= 1_024 * 1_024 else { throw ProfileImageUploadError.imageTooLarge }

        let checksum = Data(SHA256.hash(data: data))
        let checksumHex = checksum.map { String(format: "%02x", $0) }.joined()
        let descriptor: AvatarUploadResponse = try await api.send(try APIRequest(
            method: .post,
            path: "/me/avatar-upload",
            headers: mutationHeaders(),
            body: AvatarUploadInput(
                byteLength: data.count,
                checksumSHA256: checksumHex
            )
        ))
        try await uploadAvatar(
            data,
            checksumBase64: checksum.base64EncodedString(),
            instruction: descriptor.upload
        )
        return descriptor.avatarURL
    }

    public func saveCurrentProfile(_ input: ProfileInput) async throws -> Profile {
        try await api.send(try APIRequest(
            method: .put,
            path: "/me",
            headers: mutationHeaders(),
            body: input
        ))
    }

    public func profile(id: UUID) async throws -> Profile {
        try await api.send(APIRequest(method: .get, path: "/profiles/\(id.apiString)"))
    }

    public func search(
        query: String,
        cursor: String?,
        limit: Int
    ) async throws -> CursorPage<ProfileSummary> {
        try await api.send(APIRequest(
            method: .get,
            path: "/profiles",
            queryItems: pageQuery(cursor: cursor, limit: limit) + [
                URLQueryItem(name: "query", value: query),
            ]
        ))
    }

    public func following(
        cursor: String?,
        limit: Int
    ) async throws -> CursorPage<ProfileSummary> {
        try await api.send(APIRequest(
            method: .get,
            path: "/profiles",
            queryItems: pageQuery(cursor: cursor, limit: limit) + [
                URLQueryItem(name: "following", value: "true"),
            ]
        ))
    }

    public func followers(
        profileID: UUID,
        cursor: String?,
        limit: Int
    ) async throws -> CursorPage<ProfileSummary> {
        try await api.send(APIRequest(
            method: .get,
            path: "/profiles/\(profileID.apiString)/followers",
            queryItems: pageQuery(cursor: cursor, limit: limit)
        ))
    }

    public func following(
        profileID: UUID,
        cursor: String?,
        limit: Int
    ) async throws -> CursorPage<ProfileSummary> {
        try await api.send(APIRequest(
            method: .get,
            path: "/profiles/\(profileID.apiString)/following",
            queryItems: pageQuery(cursor: cursor, limit: limit)
        ))
    }

    public func setFollowing(profileID: UUID, following: Bool) async throws -> FollowResult {
        try await api.send(APIRequest(
            method: following ? .put : .delete,
            path: "/profiles/\(profileID.apiString)/follow",
            headers: mutationHeaders()
        ))
    }

    public func matchContacts(nameHashes: [String]) async throws -> CursorPage<ProfileSummary> {
        try await api.send(try APIRequest(
            method: .post,
            path: "/contacts/matches",
            headers: mutationHeaders(),
            body: ContactMatchInput(nameHashes: nameHashes)
        ))
    }

    public func registerDevice(_ input: DeviceInstallationInput) async throws {
        let result: DeviceInstallationResponse = try await api.send(try APIRequest(
            method: .put,
            path: "/device-installations",
            headers: mutationHeaders(),
            body: input
        ))
        guard result.deviceID == input.deviceID else { throw APITransportError.invalidResponse }
        guard result.registered else { throw DeviceRegistrationError.unavailable }
    }

    public func removeDevice(deviceID: String) async throws {
        let _: EmptyResponse = try await api.send(APIRequest(
            method: .delete,
            path: "/device-installations/\(deviceID)",
            headers: mutationHeaders()
        ))
    }

    public func send(_ input: QuestionInput, idempotencyKey: UUID) async throws -> Question {
        try await api.send(try APIRequest(
            method: .post,
            path: "/questions",
            headers: mutationHeaders(idempotencyKey),
            body: input
        ))
    }

    public func answerableQuestions(
        cursor: String?,
        limit: Int
    ) async throws -> CursorPage<Question> {
        try await api.send(APIRequest(
            method: .get,
            path: "/questions/answerable",
            queryItems: pageQuery(cursor: cursor, limit: limit)
        ))
    }

    public func decline(id: UUID) async throws -> Question {
        try await api.send(APIRequest(
            method: .post,
            path: "/questions/\(id.apiString)/decline",
            headers: mutationHeaders()
        ))
    }

    public func reel(id: UUID) async throws -> Reel {
        try await api.send(APIRequest(method: .get, path: "/reels/\(id.apiString)"))
    }

    public func feed(cursor: String?, limit: Int) async throws -> CursorPage<Reel> {
        try await api.send(APIRequest(
            method: .get,
            path: "/feed",
            queryItems: pageQuery(cursor: cursor, limit: limit)
        ))
    }

    public func reels(
        profileID: UUID,
        cursor: String?,
        limit: Int
    ) async throws -> CursorPage<Reel> {
        try await api.send(APIRequest(
            method: .get,
            path: "/profiles/\(profileID.apiString)/reels",
            queryItems: pageQuery(cursor: cursor, limit: limit)
        ))
    }

    public func playbackSession(reelID: UUID) async throws -> PlaybackSession {
        try await api.send(try APIRequest(
            method: .post,
            path: "/media/playback-session",
            headers: mutationHeaders(),
            body: ReelIDInput(reelID: reelID.apiString)
        ))
    }

    public func setLiked(
        reelID: UUID,
        liked: Bool,
        idempotencyKey: UUID
    ) async throws -> ReelLikeResult {
        try await api.send(APIRequest(
            method: liked ? .put : .delete,
            path: "/reels/\(reelID.apiString)/like",
            headers: mutationHeaders(idempotencyKey)
        ))
    }

    public func comments(
        reelID: UUID,
        cursor: String?,
        limit: Int
    ) async throws -> CursorPage<ReelComment> {
        try await api.send(APIRequest(
            method: .get,
            path: "/reels/\(reelID.apiString)/comments",
            queryItems: pageQuery(cursor: cursor, limit: limit)
        ))
    }

    public func addComment(
        reelID: UUID,
        text: String,
        idempotencyKey: UUID
    ) async throws -> ReelComment {
        try await api.send(try APIRequest(
            method: .post,
            path: "/reels/\(reelID.apiString)/comments",
            headers: mutationHeaders(idempotencyKey),
            body: CommentInput(text: text)
        ))
    }

    public func recordView(reelID: UUID) async throws -> ReelViewResult {
        try await api.send(APIRequest(
            method: .post,
            path: "/reels/\(reelID.apiString)/views"
        ))
    }

    public func recordShare(
        reelID: UUID,
        idempotencyKey: UUID
    ) async throws -> ReelShareResult {
        try await api.send(APIRequest(
            method: .post,
            path: "/reels/\(reelID.apiString)/shares",
            headers: mutationHeaders(idempotencyKey)
        ))
    }

    public func createAttempt(
        chapters: [PublishChapterManifest],
        idempotencyKey: UUID
    ) async throws -> PublishAttempt {
        try await api.send(try APIRequest(
            method: .post,
            path: "/reel-publish-attempts",
            headers: mutationHeaders(idempotencyKey),
            body: PublishAttemptInput(chapters: chapters)
        ))
    }

    public func attempt(id: UUID) async throws -> PublishAttempt {
        try await api.send(APIRequest(
            method: .get,
            path: "/reel-publish-attempts/\(id.apiString)"
        ))
    }

    public func renewAttempt(id: UUID) async throws -> PublishAttempt {
        try await mutateAttempt(id: id, action: "renew")
    }

    public func retryAttempt(id: UUID) async throws -> PublishAttempt {
        try await mutateAttempt(id: id, action: "retry")
    }

    public func cancelAttempt(id: UUID) async throws -> PublishAttempt {
        try await mutateAttempt(id: id, action: "cancel")
    }

    public func createUpload(
        attemptID: UUID,
        byteLength: Int64,
        checksumSHA256: String
    ) async throws -> PublishUploadResponse {
        try await api.send(try APIRequest(
            method: .post,
            path: "/reel-publish-attempts/\(attemptID.apiString)/upload",
            headers: mutationHeaders(),
            body: UploadInput(
                byteLength: byteLength,
                checksumSHA256: checksumSHA256
            )
        ))
    }

    private func mutateAttempt(id: UUID, action: String) async throws -> PublishAttempt {
        try await api.send(APIRequest(
            method: .post,
            path: "/reel-publish-attempts/\(id.apiString)/\(action)",
            headers: mutationHeaders()
        ))
    }

    private func uploadAvatar(
        _ data: Data,
        checksumBase64: String,
        instruction: UploadInstruction
    ) async throws {
        guard instruction.method.uppercased() == "PUT",
              instruction.url.scheme?.lowercased() == "https",
              instruction.expiresAt > .now,
              header(named: "content-type", in: instruction.requiredHeaders)?.lowercased()
                == "image/jpeg",
              header(named: "content-length", in: instruction.requiredHeaders)
                == String(data.count),
              header(named: "x-amz-checksum-sha256", in: instruction.requiredHeaders)
                == checksumBase64,
              header(named: "x-amz-server-side-encryption", in: instruction.requiredHeaders)
                == "AES256"
        else {
            throw ProfileImageUploadError.invalidInstruction
        }

        var request = URLRequest(url: instruction.url)
        request.httpMethod = "PUT"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        for (name, value) in instruction.requiredHeaders {
            guard !name.isEmpty,
                  !name.contains("\r"),
                  !name.contains("\n"),
                  !value.contains("\r"),
                  !value.contains("\n")
            else {
                throw ProfileImageUploadError.invalidInstruction
            }
            request.setValue(value, forHTTPHeaderField: name)
        }

        let (_, response) = try await uploadSession.upload(for: request, from: data)
        guard let http = response as? HTTPURLResponse else {
            throw ProfileImageUploadError.invalidInstruction
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            throw ProfileImageUploadError.uploadRejected(http.statusCode)
        }
    }

    private func header(named target: String, in headers: [String: String]) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(target) == .orderedSame }?.value
    }

    private func mutationHeaders(_ idempotencyKey: UUID = UUID()) -> [String: String] {
        ["Idempotency-Key": idempotencyKey.apiString]
    }

    private func pageQuery(cursor: String?, limit: Int) -> [URLQueryItem] {
        var items = [URLQueryItem(name: "limit", value: String(limit))]
        if let cursor { items.append(URLQueryItem(name: "cursor", value: cursor)) }
        return items
    }
}

private struct DeviceInstallationResponse: Decodable, Sendable {
    let deviceID: String
    let registered: Bool

    enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case registered
    }
}

private struct ContactMatchInput: Encodable, Sendable {
    let nameHashes: [String]
}

private struct AvatarUploadInput: Encodable, Sendable {
    let byteLength: Int
    let checksumSHA256: String

    enum CodingKeys: String, CodingKey {
        case byteLength
        case checksumSHA256 = "checksumSha256"
    }
}

private struct ReelIDInput: Encodable, Sendable {
    let reelID: String
    enum CodingKeys: String, CodingKey { case reelID = "reelId" }
}

private struct CommentInput: Encodable, Sendable {
    let text: String
}

private struct PublishAttemptInput: Encodable, Sendable {
    let chapters: [PublishChapterManifest]
    let endCardDurationMs = FiveQLimits.endCardDurationMilliseconds
}

private struct UploadInput: Encodable, Sendable {
    let byteLength: Int64
    let checksumSHA256: String
    enum CodingKeys: String, CodingKey {
        case byteLength
        case checksumSHA256 = "checksumSha256"
    }
}

private struct SignedPart: Decodable, Sendable {
    let upload: UploadInstruction
}

private struct CompletedUpload: Decodable, Sendable {
    let attempt: PublishAttempt
}

private struct CompletionInput: Encodable, Sendable {
    let byteLength: Int64
    let checksumSha256: String
    let parts: [RenderPart]
}

private final class PartTransferDelegate: NSObject, URLSessionTaskDelegate {
    let progress: @Sendable (Int64) -> Void

    init(progress: @escaping @Sendable (Int64) -> Void) {
        self.progress = progress
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64
    ) {
        progress(totalBytesSent)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}

extension RESTRepository: RenderPartRepository {
    public func uploadPart(
        attemptID: UUID,
        part: RenderPart,
        data: Data,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let signed: SignedPart = try await api.send(try APIRequest(
            method: .post, path: "/reel-publish-attempts/\(attemptID.apiString)/parts",
            headers: mutationHeaders(), body: part
        ))
        try Task.checkCancellation()
        let instruction = signed.upload
        let headers = instruction.requiredHeaders
        let checksum = Data(SHA256.hash(data: data)).base64EncodedString()
        guard instruction.url.scheme?.lowercased() == "https", instruction.method == "PUT",
              instruction.expiresAt > .now, data.count == part.byteLength,
              header(named: "content-length", in: headers) == String(data.count),
              header(named: "content-type", in: headers) == "video/mp4",
              header(named: "x-amz-checksum-sha256", in: headers) == checksum,
              header(named: "x-amz-server-side-encryption", in: headers) == "AES256",
              header(named: "if-none-match", in: headers) == "*" else {
            throw RenderPartError.invalidInstruction
        }
        var request = URLRequest(url: instruction.url)
        request.httpMethod = "PUT"
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 60
        for (name, value) in headers {
            guard !name.isEmpty, !name.contains(where: \.isNewline), !value.contains(where: \.isNewline)
            else { throw RenderPartError.invalidInstruction }
            request.setValue(value, forHTTPHeaderField: name)
        }
        let (_, response) = try await uploadSession.upload(
            for: request, from: data, delegate: PartTransferDelegate(progress: progress)
        )
        guard let http = response as? HTTPURLResponse else { throw RenderPartError.invalidInstruction }
        // The key includes attempt, index and SHA-256. A lost PUT response
        // can be retried safely. The validator independently checks every part.
        guard (200..<300).contains(http.statusCode) || http.statusCode == 412 else {
            throw RenderPartError.rejected(http.statusCode)
        }
    }

    public func completeUpload(
        attemptID: UUID, byteLength: Int64, checksumSHA256: String, parts: [RenderPart]
    ) async throws -> PublishAttempt {
        let response: CompletedUpload = try await api.send(try APIRequest(
            method: .post, path: "/reel-publish-attempts/\(attemptID.apiString)/complete",
            headers: mutationHeaders(),
            body: CompletionInput(byteLength: byteLength, checksumSha256: checksumSHA256, parts: parts)
        ))
        return response.attempt
    }
}
