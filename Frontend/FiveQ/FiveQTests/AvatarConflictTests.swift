import FiveQData
import FiveQDomain
import Foundation
import Testing
@testable import FiveQ

@MainActor
@Test("A text edit after another device changes the photo preserves that photo in setup and settings")
func staleAvatarTextEdit() async throws {
    let original = avatarTestProfile()
    let edit = ProfileInput(
        handle: "updated", displayName: "Avery Lee", avatarURL: original.avatarURL, bio: "Travel"
    )
    let fresh = Profile(
        id: original.id, handle: edit.handle, displayName: edit.displayName,
        avatarURL: URL(string: "https://media.example.com/avatars/new.jpg"), bio: edit.bio
    )
    for onboarding in [false, true] {
        let api = AvatarSaveAPI(onboarding: onboarding, original: original, updated: fresh)
        let session = await api.session()
        if onboarding {
            let created = await session.saveOnboardingProfile(ProfileInput(
                handle: original.handle, displayName: original.displayName
            ))
            try #require(created)
        }
        let saved = onboarding
            ? await session.saveOnboardingProfile(edit)
            : await session.updateProfile(edit)
        #expect(saved)
        #expect((session.authenticatedProfile ?? session.onboardingProfile) == fresh)
        let attempts = await api.attempts
        #expect(attempts == [edit, ProfileInput(handle: edit.handle, displayName: edit.displayName, bio: edit.bio)])
        await session.signOut()
    }
}

@MainActor
@Test("Only stale cached pictures get one retry, never explicit changes, removals or other errors")
func avatarRetryBoundaries() async throws {
    let original = avatarTestProfile()
    func edit(_ url: URL?, remove: Bool = false) -> ProfileInput {
        ProfileInput(handle: original.handle, displayName: "Updated", avatarURL: url, removeAvatar: remove)
    }
    let textOnly = edit(original.avatarURL)
    for (input, status, code, expectedAttempts) in [
        (textOnly, 409, "stale_avatar_upload", 2),
        (textOnly, 409, "handle_unavailable", 1),
        (textOnly, 500, "stale_avatar_upload", 1),
        (edit(nil, remove: true), 409, "stale_avatar_upload", 1),
        (edit(URL(string: "https://media.example.com/avatars/swap.jpg")), 409, "stale_avatar_upload", 1),
        (edit(nil), 409, "stale_avatar_upload", 1)
    ] {
        let api = AvatarSaveAPI(original: original, status: status, code: code)
        let session = await api.session()
        let saved = await session.updateProfile(input)
        #expect(!saved)
        #expect(session.authenticatedProfile == original)
        let attempts = await api.attempts
        #expect(attempts.count == expectedAttempts)
        await session.signOut()
    }
}

@MainActor
@Test("A delayed avatar conflict after sign-out cannot resubmit the previous account's edits")
func avatarConflictAfterSignOut() async {
    let original = avatarTestProfile()
    let api = AvatarSaveAPI(original: original)
    let session = await api.session()
    await api.beforeConflict { await session.signOut() }
    let saved = await session.updateProfile(ProfileInput(
        handle: original.handle, displayName: "Updated", avatarURL: original.avatarURL
    ))
    let attempts = await api.attempts
    #expect(!saved)
    #expect(session.authenticatedProfile == nil)
    #expect(session.errorMessage == nil)
    #expect(attempts.count == 1)
}

private func avatarTestProfile() -> Profile {
    Profile(id: UUID(), handle: "avery", displayName: "Avery",
            avatarURL: URL(string: "https://media.example.com/avatars/original.jpg"))
}

private actor AvatarSaveAPI: APIClient {
    private var onboarding: Bool
    private let original: Profile
    private let updated: Profile?
    private let status: Int
    private let code: String
    private var onConflict: (@MainActor @Sendable () async -> Void)?
    private(set) var attempts: [ProfileInput] = []

    init(onboarding: Bool = false, original: Profile, updated: Profile? = nil,
         status: Int = 409, code: String = "stale_avatar_upload") {
        self.onboarding = onboarding
        self.original = original
        self.updated = updated
        self.status = status
        self.code = code
    }

    @MainActor
    func session() async -> SessionController {
        let session = SessionController(
            auth: InMemoryAuthRepository(), profiles: RESTRepository(api: self), credentials: .ephemeral()
        )
        await session.signIn(email: "avery@example.com", password: UUID().uuidString)
        return session
    }

    func beforeConflict(_ action: @escaping @MainActor @Sendable () async -> Void) { onConflict = action }

    func send<Response>(_ request: APIRequest<Response>) async throws -> Response
        where Response: Decodable & Sendable
    {
        let detail = try JSONDecoder().decode(APIErrorDetail.self, from: Data("""
            {"code":"\(code)","message":"Conflict","retryable":false,"fieldErrors":{},"requestId":"test"}
            """.utf8))
        guard request.key.path == "/me", let initial = original as? Response else {
            throw MockAPIClientError.missingFixture(request.key)
        }
        if request.key.method == .get {
            if onboarding { throw APITransportError.api(statusCode: 404, detail: detail) }
            return initial
        }
        if onboarding {
            onboarding = false
            return initial
        }
        attempts.append(try JSONDecoder().decode(ProfileInput.self, from: request.body ?? Data()))
        if attempts.count == 2, let updated, let response = updated as? Response { return response }
        let action = onConflict
        onConflict = nil
        await action?()
        throw APITransportError.api(statusCode: status, detail: detail)
    }
}
