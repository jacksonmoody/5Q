import FiveQData
import FiveQDomain
import Foundation
import Testing
@testable import FiveQ

@MainActor
@Test("A delayed refresh failure cannot sign out the next account or retry using its session")
func staleRefreshAfterAccountSwitch() async throws {
    for errorCode in ["NotAuthorizedException", "network_error"] {
        let accounts = SuspendedRefreshAccounts()
        let vault = CredentialVault.ephemeral()
        let session = SessionController(
            auth: accounts, profiles: RESTRepository(api: accounts), credentials: vault
        )
        await session.signIn(email: "first@example.com", password: UUID().uuidString)
        let first = try #require(session.authenticatedProfile)
        // Expire the access token without advancing the scheduled refresh timer.
        try await vault.install(AuthTokens(
            accessToken: "expired", idToken: "expired", refreshToken: "first", expiresAt: .distantPast
        ))
        let foreground = Task { await session.ensureFreshSession() }
        let deadline = Date.now.addingTimeInterval(3)
        while !(await accounts.isSuspended), Date.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let suspended = await accounts.isSuspended
        try #require(suspended)

        await session.signOut()
        await session.signIn(email: "second@example.com", password: UUID().uuidString)
        let second = try #require(session.authenticatedProfile)
        #expect(second.id != first.id)
        await accounts.failRefresh(code: errorCode)
        await foreground.value

        #expect(session.authenticatedProfile == second)
        let active = try await vault.storedRefreshToken()
        let calls = await accounts.refreshCalls
        #expect(active == "second")
        #expect(calls == 1)
        await session.signOut()
    }
}

private actor SuspendedRefreshAccounts: AuthRepository, APIClient {
    private var profile: Profile?
    private var pending: CheckedContinuation<AuthTokens, any Error>?
    private(set) var refreshCalls = 0
    var isSuspended: Bool { pending != nil }

    func signIn(email: String, password: String) async throws -> AuthTokens {
        let handle = String(email.prefix { $0 != "@" })
        profile = Profile(id: UUID(), handle: handle, displayName: handle)
        return AuthTokens(
            accessToken: handle, idToken: handle, refreshToken: handle,
            expiresAt: .now.addingTimeInterval(3_600)
        )
    }

    func send<Response>(_ request: APIRequest<Response>) async throws -> Response
        where Response: Decodable & Sendable
    {
        guard let profile, let result = profile as? Response else { throw CognitoAuthError.invalidResponse }
        return result
    }

    func refresh(refreshToken: String) async throws -> AuthTokens {
        refreshCalls += 1
        guard refreshCalls == 1 else { throw CognitoAuthError.invalidResponse }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }

    func failRefresh(code: String) {
        pending?.resume(throwing: CognitoAuthError.actionFailed(code: code))
        pending = nil
    }

    func revoke(refreshToken: String) async throws {}
    func signUp(email: String, password: String) async throws -> SignUpResult {
        throw CognitoAuthError.invalidResponse
    }
    func confirmSignUp(email: String, code: String) async throws {}
    func resendConfirmationCode(email: String) async throws {}
    func beginPasswordReset(email: String) async throws {}
    func confirmPasswordReset(email: String, code: String, newPassword: String) async throws {}
}
