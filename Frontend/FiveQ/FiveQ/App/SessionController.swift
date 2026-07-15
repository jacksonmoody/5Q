import FiveQData
import FiveQDomain
import Foundation
import Observation

@MainActor
@Observable
final class SessionController {
    enum SignInCallout: Equatable {
        case emailVerified
        case passwordReset

        var message: String {
            switch self {
            case .emailVerified:
                "Email verified. Sign in below to continue."
            case .passwordReset:
                "Password reset. Sign in below with your new credentials."
            }
        }
    }

    enum SignedOutContext: Equatable {
        case welcome
        case authentication(SignInCallout?)

        var startsInAuthentication: Bool {
            if case .authentication = self { return true }
            return false
        }

        var callout: SignInCallout? {
            if case .authentication(let callout) = self { return callout }
            return nil
        }
    }

    enum Phase {
        case restoring
        case signedOut(SignedOutContext)
        case awaitingConfirmation(email: String)
        case onboarding
        case authenticated(Profile)
        case failedConfiguration(String)
    }

    private(set) var phase: Phase = .restoring
    private(set) var isWorking = false
    private(set) var errorMessage: String?
    private(set) var resendAvailableAt: Date?
    private(set) var recoveryAvailableAt: Date?
    private(set) var suggestedEmail = ""
    private(set) var onboardingProfile: Profile?

    private let auth: any AuthRepository
    private let profiles: any ProfileRepository
    private let credentials: CredentialVault
    private var refreshTask: Task<Void, Never>?
    private var restoreRetryTask: Task<Void, Never>?
    private var isRefreshingToken = false

    init(dependencies: AppDependencies) {
        auth = dependencies.auth
        profiles = dependencies.repository
        credentials = dependencies.credentials
    }

    var authenticatedProfile: Profile? {
        if case .authenticated(let profile) = phase { return profile }
        return nil
    }

    func restore() async {
        guard case .restoring = phase else { return }
        restoreRetryTask = nil
        do {
            guard let refreshToken = try await credentials.storedRefreshToken() else {
                phase = .signedOut(.welcome)
                return
            }
            let tokens = try await auth.refresh(refreshToken: refreshToken)
            try await credentials.install(tokens)
            scheduleRefresh(for: tokens)
            try await loadProfileAfterAuthentication()
            errorMessage = nil
        } catch {
            if Self.isTerminalAuthenticationError(error) {
                try? await credentials.clear()
                phase = .signedOut(.welcome)
            } else {
                // Preserve the device-only refresh token across an offline
                // launch, a waking Aurora cluster, or another transient
                // service failure. Restoration retries without requiring the
                // person to sign in again.
                errorMessage = "5Q is Reconnecting…"
                scheduleRestoreRetry(after: 15)
            }
        }
    }

    func signUp(email: String, password: String) async {
        await perform {
            let normalizedEmail = Self.normalizedEmail(email)
            let result = try await auth.signUp(
                email: normalizedEmail,
                password: password
            )
            suggestedEmail = normalizedEmail
            phase = result.confirmed
                ? .signedOut(.authentication(.emailVerified))
                : .awaitingConfirmation(email: normalizedEmail)
            resendAvailableAt = .now.addingTimeInterval(60)
        }
    }

    func confirmSignUp(email: String, code: String) async {
        await perform {
            let normalizedEmail = Self.normalizedEmail(email)
            try await auth.confirmSignUp(email: normalizedEmail, code: code)
            suggestedEmail = normalizedEmail
            phase = .signedOut(.authentication(.emailVerified))
        }
    }

    func resendConfirmation(email: String) async {
        guard resendAvailableAt.map({ $0 <= .now }) ?? true else { return }
        await perform {
            try await auth.resendConfirmationCode(email: Self.normalizedEmail(email))
            resendAvailableAt = .now.addingTimeInterval(60)
        }
    }

    func signIn(email: String, password: String) async {
        await perform {
            let normalizedEmail = Self.normalizedEmail(email)
            let tokens: AuthTokens
            do {
                tokens = try await auth.signIn(
                    email: normalizedEmail,
                    password: password
                )
            } catch let error as CognitoAuthError {
                if case .actionFailed(let code, _) = error,
                   code == "UserNotConfirmedException"
                {
                    suggestedEmail = normalizedEmail
                    phase = .awaitingConfirmation(email: normalizedEmail)
                    resendAvailableAt = nil
                    return
                }
                throw error
            }
            try await credentials.install(tokens)
            scheduleRefresh(for: tokens)
            suggestedEmail = normalizedEmail
            try await loadProfileAfterAuthentication()
        }
    }

    func beginPasswordReset(email: String) async {
        guard recoveryAvailableAt.map({ $0 <= .now }) ?? true else { return }
        await perform {
            let normalizedEmail = Self.normalizedEmail(email)
            try await auth.beginPasswordReset(email: normalizedEmail)
            suggestedEmail = normalizedEmail
            recoveryAvailableAt = .now.addingTimeInterval(60)
        }
    }

    func confirmPasswordReset(email: String, code: String, password: String) async {
        await perform {
            let normalizedEmail = Self.normalizedEmail(email)
            try await auth.confirmPasswordReset(
                email: normalizedEmail,
                code: code,
                newPassword: password
            )
            suggestedEmail = normalizedEmail
            phase = .signedOut(.authentication(.passwordReset))
        }
    }

    func updateProfile(_ input: ProfileInput, avatarJPEGData: Data? = nil) async {
        await perform {
            let profile = try await profiles.saveCurrentProfile(
                try await preparedProfileInput(input, avatarJPEGData: avatarJPEGData)
            )
            phase = .authenticated(profile)
        }
    }

    func saveOnboardingProfile(_ input: ProfileInput, avatarJPEGData: Data? = nil) async {
        guard case .onboarding = phase else { return }
        await perform {
            onboardingProfile = try await profiles.saveCurrentProfile(
                try await preparedProfileInput(input, avatarJPEGData: avatarJPEGData)
            )
        }
    }

    func finishOnboarding() {
        guard case .onboarding = phase, let profile = onboardingProfile else { return }
        errorMessage = nil
        onboardingProfile = nil
        phase = .authenticated(profile)
    }

    func refreshCurrentProfile() async {
        guard authenticatedProfile != nil else { return }
        await perform {
            guard let profile = try await profiles.currentProfile() else {
                onboardingProfile = nil
                phase = .onboarding
                return
            }
            onboardingProfile = nil
            phase = .authenticated(profile)
        }
    }

    func ensureFreshSession() async {
        do {
            if await credentials.accessToken() != nil { return }
            try await rotateRefreshTokenWithBackoff()
        } catch {
            await signOut()
        }
    }

    func signOut() async {
        restoreRetryTask?.cancel()
        restoreRetryTask = nil
        refreshTask?.cancel()
        if let refreshToken = try? await credentials.storedRefreshToken() {
            try? await auth.revoke(refreshToken: refreshToken)
        }
        try? await credentials.clear()
        onboardingProfile = nil
        phase = .signedOut(.welcome)
    }

    func clearError() { errorMessage = nil }

    func showConfirmation(email: String) {
        let normalizedEmail = Self.normalizedEmail(email)
        guard !normalizedEmail.isEmpty else { return }
        suggestedEmail = normalizedEmail
        errorMessage = nil
        resendAvailableAt = nil
        phase = .awaitingConfirmation(email: normalizedEmail)
    }

    func cancelConfirmation() {
        errorMessage = nil
        phase = .signedOut(.authentication(nil))
    }

    private func loadProfileAfterAuthentication() async throws {
        if let profile = try await profiles.currentProfile() {
            onboardingProfile = nil
            phase = .authenticated(profile)
        } else {
            onboardingProfile = nil
            phase = .onboarding
        }
    }

    private func preparedProfileInput(
        _ input: ProfileInput,
        avatarJPEGData: Data?
    ) async throws -> ProfileInput {
        guard let avatarJPEGData else { return input }
        let avatarURL = try await profiles.uploadAvatarJPEG(avatarJPEGData)
        return ProfileInput(
            handle: input.handle,
            displayName: input.displayName,
            avatarURL: avatarURL,
            removeAvatar: false,
            bio: input.bio
        )
    }

    private func scheduleRefresh(for tokens: AuthTokens) {
        let delay = max(1, tokens.expiresAt.timeIntervalSinceNow - 120)
        scheduleRefreshAttempt(after: delay)
    }

    private func scheduleRestoreRetry(after delay: TimeInterval) {
        restoreRetryTask?.cancel()
        restoreRetryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                await self?.restore()
            } catch {}
        }
    }

    private func scheduleRefreshAttempt(after delay: TimeInterval) {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                try await self?.rotateRefreshTokenWithBackoff()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self else { return }
                if Self.isRetryableRefreshError(error) {
                    self.scheduleRefreshAttempt(after: 60)
                } else {
                    await self.signOut()
                }
            }
        }
    }

    private func rotateRefreshTokenWithBackoff() async throws {
        let delays: [TimeInterval] = [0, 2, 10, 30]
        for (index, delay) in delays.enumerated() {
            if delay > 0 {
                try await Task.sleep(for: .seconds(delay))
            }
            do {
                try await rotateRefreshToken()
                return
            } catch {
                guard index < delays.count - 1,
                      Self.isRetryableRefreshError(error)
                else {
                    throw error
                }
            }
        }
    }

    private func rotateRefreshToken() async throws {
        while isRefreshingToken {
            try await Task.sleep(for: .milliseconds(100))
        }
        isRefreshingToken = true
        defer { isRefreshingToken = false }
        guard let refreshToken = try await credentials.storedRefreshToken() else {
            phase = .signedOut(.welcome)
            return
        }
        let tokens = try await auth.refresh(refreshToken: refreshToken)
        try await credentials.install(tokens)
        scheduleRefresh(for: tokens)
    }

    private static func normalizedEmail(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func isRetryableRefreshError(_ error: Error) -> Bool {
        guard case .actionFailed(let code, _) = error as? CognitoAuthError else {
            return false
        }
        return code == "network_error"
            || code.contains("TooManyRequests")
            || code.contains("InternalError")
            || code.contains("ServiceUnavailable")
    }

    private static func isTerminalAuthenticationError(_ error: Error) -> Bool {
        if case APITransportError.authenticationRequired = error { return true }
        guard case .actionFailed(let code, _) = error as? CognitoAuthError else {
            return false
        }
        return code.contains("NotAuthorized") || code.contains("UserNotFound")
    }

    private func perform(_ operation: () async throws -> Void) async {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            try await operation()
        } catch is CancellationError {
            return
        } catch {
            #if DEBUG
            print("Authentication request failed: \(String(reflecting: error))")
            #endif
            errorMessage = Self.userMessage(for: error)
        }
    }

    static func userMessage(for error: Error) -> String {
        if let transport = error as? APITransportError {
            switch transport {
            case .api(_, let detail): return detail.message
            case .authenticationRequired: return "Please sign in again."
            default: return "5Q encountered an error. Please try again."
            }
        }
        guard let cognito = error as? CognitoAuthError else {
            return "That request could not be completed. Check the information and try again."
        }
        switch cognito {
        case .invalidResponse:
            return "5Q received an unexpected response. Please try again."
        case .unsupportedChallenge:
            return "This sign-in method isn’t supported yet."
        case .actionFailed(let code, _):
            switch code {
            case "network_error":
                return "Network error. Check your connection and try again."
            case "InvalidPasswordException":
                return "Password requires 12 or more characters with uppercase and lowercase letters, a number, and a symbol."
            case "InvalidParameterException":
                return "Enter a valid email address and check the password requirements."
            case "UsernameExistsException", "AliasExistsException":
                return "An account already exists with that email. Please try a new email address or sign in."
            case "UserNotConfirmedException":
                return "Confirm your email before signing in."
            case "CodeMismatchException":
                return "That confirmation code isn’t correct. Check your email and try again."
            case "ExpiredCodeException":
                return "That confirmation code has expired. Request a new one and try again."
            case "CodeDeliveryFailureException", "LimitExceededException":
                return "We couldn’t send another email right now. Wait a few minutes, then try again."
            case "TooManyRequestsException", "TooManyFailedAttemptsException":
                return "Too many attempts were made. Wait a few minutes and try again."
            case "NotAuthorizedException", "UserNotFoundException":
                return "The email or password is incorrect."
            case "PasswordResetRequiredException":
                return "Reset your password before signing in."
            case "ForbiddenException":
                return "This request was blocked. Please try again later."
            case "InternalErrorException", "ServiceUnavailableException":
                return "The sign-in service is temporarily unavailable. Please try again shortly."
            default:
                return "That request could not be completed. Check the information and try again."
            }
        }
    }
}
