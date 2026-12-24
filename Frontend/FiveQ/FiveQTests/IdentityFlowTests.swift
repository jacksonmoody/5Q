import FiveQData
import FiveQDomain
import Foundation
import Testing
@testable import FiveQ

@MainActor
private func newMemberSession() -> SessionController {
    SessionController(
        auth: InMemoryAuthRepository(),
        profiles: InMemoryFiveQRepository(includeCurrentProfile: false),
        credentials: .ephemeral()
    )
}

@MainActor
@Test("Registration and password recovery accept interior spaces but reject outer whitespace")
func passwordWhitespaceAndLimits() {
    let phrase = "Correct Horse1!"
    #expect(RegistrationPasswordPolicy.isValid(phrase))
    #expect(RegistrationPasswordPolicy.isValid("Correct  Horse1!"))
    for invalid in [" " + phrase, phrase + " ", "\t" + phrase, phrase + "\n"] {
        #expect(!RegistrationPasswordPolicy.isValid(invalid))
        #expect(RegistrationPasswordPolicy.guidance(for: invalid).contains("beginning or end"))
    }
    let minimum = "Aa1!" + String(repeating: "a", count: 8)
    let maximum = "Aa1!" + String(repeating: "a", count: 252)
    #expect(!RegistrationPasswordPolicy.isValid(String(minimum.dropLast())))
    #expect(RegistrationPasswordPolicy.isValid(minimum))
    #expect(RegistrationPasswordPolicy.isValid(maximum))
    #expect(!RegistrationPasswordPolicy.isValid(maximum + "a"))
}

@MainActor
@Test("Cognito username length applies after email normalization")
func emailUsernameLength() {
    let address = String(repeating: "a", count: 60) + "@" + String(repeating: "B", count: 63) + ".com"
    #expect(address.count == 128)
    #expect(EmailAddressValidation.isValid("  \(address)\n"))
    #expect(!EmailAddressValidation.isTooLong("  \(address)\n"))
    #expect(EmailAddressValidation.isTooLong("a" + address))
    #expect(!EmailAddressValidation.isValid("a" + address))
    #expect(!EmailAddressValidation.isValid("a b@example.com"))
}

@MainActor
@Test("Verification accepts grouped codes without dropping leading zeros")
func pastedVerificationCode() {
    for input in ["000123", "000 123", "\n000-123\n", "000‑123", "000–123"] {
        let code = VerificationCodeField.normalized(input)
        #expect(code == "000123")
        #expect(VerificationCodeField.isValid(code))
    }
    for input in ["", "12345", "1234567", "12O456", "１２３４５６"] {
        #expect(!VerificationCodeField.isValid(input))
    }
}

@MainActor
@Test("Leaving for Mail or tapping Back preserves the pending address and resend deadline")
func verificationReturnsFromMail() async throws {
    let session = newMemberSession()
    await session.signUp(email: "  Someone@Example.com ", password: "CorrectHorse1!")
    let deadline = try #require(session.resendAvailableAt)
    await session.ensureFreshSession()
    guard case .awaitingConfirmation(let email) = session.phase else {
        Issue.record("Returning from Mail lost the confirmation screen")
        return
    }
    #expect(email == "someone@example.com")
    session.cancelConfirmation()
    #expect(session.pendingConfirmationEmail == email)
    session.showConfirmation(email: email)
    #expect(session.resendAvailableAt == deadline)
    let resent = await session.resendConfirmation(email: email)
    #expect(!resent)
    await session.confirmSignUp(email: email, code: "000123")
    #expect(session.pendingConfirmationEmail == nil)
    #expect(session.resendAvailableAt == nil)
    #expect(session.suggestedEmail == email)
}

@MainActor
@Test("Delivery errors and unconfirmed sign-ins lead to verification, and wrong codes remain retryable")
func recoverUnconfirmedAccount() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [EmailFailureProtocol.self]
    let client = URLSession(configuration: configuration)
    defer { client.invalidateAndCancel() }
    let session = SessionController(
        auth: CognitoAuthRepository(
            configuration: .init(region: "test", userPoolID: "test", clientID: "test"),
            session: client
        ),
        profiles: InMemoryFiveQRepository(includeCurrentProfile: false),
        credentials: .ephemeral()
    )
    let email = "person@example.com"
    await session.signUp(email: email, password: "CorrectHorse1!")
    #expect(session.pendingConfirmationEmail == email)
    #expect(session.errorMessage?.contains("send") == true)
    let deadline = try #require(session.resendAvailableAt)
    session.cancelConfirmation()
    await session.signIn(email: email, password: "CorrectHorse1!")
    #expect(session.resendAvailableAt == deadline)
    #expect(session.errorMessage == nil)
    await session.confirmSignUp(email: email, code: "222222")
    #expect(session.errorMessage?.contains("isn’t correct") == true)
    guard case .awaitingConfirmation(let address) = session.phase else {
        Issue.record("A mistyped code should keep the verification screen open")
        return
    }
    #expect(address == email)
}

@MainActor
@Test("An invalidated refresh token returns to sign-in instead of retrying indefinitely")
func invalidatedRefreshTokenReturnsToWelcome() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [EmailFailureProtocol.self]
    let client = URLSession(configuration: configuration)
    defer { client.invalidateAndCancel() }
    let credentials = CredentialVault.ephemeral()
    try await credentials.install(AuthTokens(
        accessToken: "expired", idToken: "expired", refreshToken: "rotated", expiresAt: .distantPast
    ))
    let session = SessionController(
        auth: CognitoAuthRepository(
            configuration: .init(region: "test", userPoolID: "test", clientID: "test"),
            session: client
        ),
        profiles: InMemoryFiveQRepository(),
        credentials: credentials
    )
    await session.restore()
    guard case .signedOut(.welcome) = session.phase else {
        Issue.record("An invalidated session should prompt for a fresh sign-in")
        return
    }
    let token = try await credentials.storedRefreshToken()
    #expect(token == nil)
}

@MainActor
@Test("Recovery deadlines apply to the requested address, then clear when the reset completes")
func recoveryAddressAndCooldown() async {
    let session = newMemberSession()
    await session.restore()
    let requested = await session.beginPasswordReset(email: " First@Example.com\n")
    #expect(requested)
    await session.ensureFreshSession()
    #expect(session.recoveryEmail == "first@example.com")
    let duplicate = await session.beginPasswordReset(email: "FIRST@example.com")
    #expect(!duplicate)
    let corrected = await session.beginPasswordReset(email: "second@example.com")
    #expect(corrected)
    let reset = await session.confirmPasswordReset(
        email: "second@example.com", code: "123456", password: "CorrectHorse1!"
    )
    #expect(reset)
    #expect(session.suggestedEmail == "second@example.com")
    #expect(session.recoveryAvailableAt == nil)
    #expect(session.recoveryEmail == nil)
}

@MainActor
@Test("A transient profile failure retries the profile without rotating fresh sign-in credentials")
func retryProfileAfterSignIn() async throws {
    let credentials = CredentialVault.ephemeral()
    let session = SessionController(
        auth: InMemoryAuthRepository(),
        profiles: RESTRepository(api: IntermittentProfileAPI()),
        credentials: credentials
    )
    await session.restore()
    await session.signIn(email: "member@example.com", password: "CorrectHorse1!")
    guard case .restoring = session.phase else {
        Issue.record("Expected a reconnecting session after a temporary profile failure")
        return
    }
    #expect(session.errorMessage != nil)
    let original = try await credentials.storedRefreshToken()
    #expect(original != nil)
    await session.restore()
    #expect(session.errorMessage == nil)
    #expect(session.authenticatedProfile?.handle == "member")
    let current = try await credentials.storedRefreshToken()
    #expect(current == original)
    await session.signOut()
    let cleared = try await credentials.storedRefreshToken()
    #expect(cleared == nil)
}

@MainActor
@Test("An unsuccessful onboarding edit keeps the prior saved profile and reports failure")
func retryOnboardingEdit() async {
    let session = newMemberSession()
    await session.signIn(email: "member@example.com", password: "CorrectHorse1!")
    let original = ProfileInput(handle: "first", displayName: "First")
    let saved = await session.saveOnboardingProfile(original)
    #expect(saved)
    let edit = ProfileInput(handle: "second", displayName: "Second")
    let failed = await session.saveOnboardingProfile(edit, avatarJPEGData: Data())
    #expect(!failed)
    #expect(session.errorMessage != nil)
    #expect(session.onboardingProfile?.handle == "first")
    let retried = await session.saveOnboardingProfile(edit)
    #expect(retried)
    session.finishOnboarding()
    #expect(session.authenticatedProfile?.handle == "second")
    await session.signOut()
}

@MainActor
@Test("Returning to onboarding can remove a saved photo and then pick a replacement")
func replaceOnboardingPhoto() async throws {
    let session = newMemberSession()
    await session.signIn(email: "profile@example.com", password: UUID().uuidString)
    let input = ProfileInput(handle: "mira", displayName: "Mira")
    let selected = await session.saveOnboardingProfile(input, avatarJPEGData: Data([1]))
    #expect(selected)
    let profile = try #require(session.onboardingProfile)
    #expect(profile.avatarURL != nil)
    let removal = ProfileInput(handle: profile.handle, displayName: profile.displayName, removeAvatar: true)
    let removed = await session.saveOnboardingProfile(removal)
    #expect(removed)
    #expect(session.onboardingProfile?.avatarURL == nil)
    let replaced = await session.saveOnboardingProfile(input, avatarJPEGData: Data([2]))
    #expect(replaced)
    session.finishOnboarding()
    #expect(session.authenticatedProfile?.id == profile.id)
    #expect(session.authenticatedProfile?.avatarURL != nil)
    await session.signOut()
}

@MainActor
@Test("Profile limits match the server for Unicode names and ASCII handles")
func profileUnicodeLimits() {
    #expect(!ProfileEditorValidation.isHandleValid("Zoë"))
    #expect(!ProfileEditorValidation.isHandleValid("user９"))
    #expect(ProfileEditorValidation.isHandleValid("  Zoe_9 "))
    #expect(ProfileEditorValidation.isDisplayNameValid(String(repeating: "🇺🇸", count: 40)))
    #expect(!ProfileEditorValidation.isDisplayNameValid(String(repeating: "🇺🇸", count: 41)))
    #expect(!ProfileEditorValidation.isBioValid(String(repeating: "🇺🇸", count: 141)))
}

// Intercept all requests locally. The only state is the operation in each request.
private nonisolated final class EmailFailureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let target = request.value(forHTTPHeaderField: "X-Amz-Target") ?? ""
        let code: String
        switch target.split(separator: ".").last {
        case "SignUp": code = "CodeDeliveryFailureException"
        case "InitiateAuth": code = "UserNotConfirmedException"
        case "ConfirmSignUp": code = "CodeMismatchException"
        case "GetTokensFromRefreshToken": code = "RefreshTokenReuseException"
        default: code = "UnexpectedOperation"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"__type":"\#(code)"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private actor IntermittentProfileAPI: APIClient {
    private var isFirstRequest = true

    func send<Response>(_ request: APIRequest<Response>) async throws -> Response
        where Response: Decodable & Sendable
    {
        guard !isFirstRequest else {
            isFirstRequest = false
            throw APITransportError.transport("offline")
        }
        let profile = Profile(id: UUID(), handle: "member", displayName: "Member")
        return try JSONDecoder().decode(Response.self, from: JSONEncoder().encode(profile))
    }
}
