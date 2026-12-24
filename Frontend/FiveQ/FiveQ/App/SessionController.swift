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
    private(set) var recoveryEmail: String?
    private(set) var pendingConfirmationEmail: String?
    private(set) var suggestedEmail = ""
    private(set) var onboardingProfile: Profile?

    private let auth: any AuthRepository
    private let profiles: any ProfileRepository
    private let credentials: CredentialVault
    private var refreshTask: Task<Void, Never>?
    private var restoreRetryTask: Task<Void, Never>?
    // Foreground refreshes can outlive sign-out, even if the timer was canceled.
    private var sessionID = UUID()
    private var refreshingSessionID: UUID?

    convenience init(dependencies: AppDependencies) {
        self.init(
            auth: dependencies.auth,
            profiles: dependencies.repository,
            credentials: dependencies.credentials
        )
    }

    init(auth: any AuthRepository, profiles: any ProfileRepository, credentials: CredentialVault) {
        self.auth = auth
        self.profiles = profiles
        self.credentials = credentials
    }

    var authenticatedProfile: Profile? {
        if case .authenticated(let profile) = phase { return profile }
        return nil
    }

    func restore() async {
        guard case .restoring = phase, !isWorking else { return }
        let id = sessionID
        isWorking = true
        defer { isWorking = false }
        restoreRetryTask?.cancel()
        restoreRetryTask = nil
        errorMessage = nil
        do {
            // A profile request may have failed after a successful sign-in.
            // Retry that request without rotating valid credentials again.
            if await credentials.accessToken() != nil {
                try await loadProfileAfterAuthentication(for: id)
            } else if let refreshToken = try await credentials.storedRefreshToken() {
                let tokens = try await auth.refresh(refreshToken: refreshToken)
                guard sessionID == id else { return }
                try await credentials.install(tokens)
                try await loadProfileAfterAuthentication(for: id)
            } else {
                phase = .signedOut(.welcome)
            }
        } catch {
            guard sessionID == id else { return }
            await handleRestoreFailure(error)
        }
    }

    func signUp(email: String, password: String) async {
        await perform {
            let normalizedEmail = Self.normalizedEmail(email)
            let result: SignUpResult
            do {
                result = try await auth.signUp(email: normalizedEmail, password: password)
            } catch CognitoAuthError.actionFailed(let code, _)
                where code == "LimitExceededException" || code == "CodeDeliveryFailureException" {
                // A failed email can still leave an unconfirmed account.
                showConfirmation(email: normalizedEmail)
                resendAvailableAt = .now.addingTimeInterval(60)
                errorMessage = "We couldn’t send the email. Request a new code in a few minutes."
                return
            }
            if result.confirmed {
                finishConfirmation(email: normalizedEmail)
            } else {
                showConfirmation(email: normalizedEmail)
                resendAvailableAt = .now.addingTimeInterval(60)
            }
        }
    }

    func confirmSignUp(email: String, code: String) async {
        await perform {
            let normalizedEmail = Self.normalizedEmail(email)
            try await auth.confirmSignUp(email: normalizedEmail, code: code)
            finishConfirmation(email: normalizedEmail)
        }
    }

    @discardableResult
    func resendConfirmation(email: String) async -> Bool {
        guard resendAvailableAt.map({ $0 <= .now }) ?? true else { return false }
        return await perform {
            try await auth.resendConfirmationCode(email: Self.normalizedEmail(email))
            resendAvailableAt = .now.addingTimeInterval(60)
        }
    }

    func signIn(email: String, password: String) async {
        await perform {
            let id = UUID()
            sessionID = id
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
                    showConfirmation(email: normalizedEmail)
                    return
                }
                throw error
            }
            guard sessionID == id else { throw CancellationError() }
            try await credentials.install(tokens)
            guard sessionID == id else { throw CancellationError() }
            suggestedEmail = normalizedEmail
            pendingConfirmationEmail = nil
            recoveryEmail = nil
            recoveryAvailableAt = nil
            resendAvailableAt = nil
            do {
                try await loadProfileAfterAuthentication(for: id)
            } catch {
                guard sessionID == id else { return }
                await handleRestoreFailure(error)
            }
        }
    }

    @discardableResult
    func beginPasswordReset(email: String) async -> Bool {
        let normalizedEmail = Self.normalizedEmail(email)
        if recoveryEmail == normalizedEmail, let recoveryAvailableAt, recoveryAvailableAt > .now {
            return false
        }
        return await perform {
            try await auth.beginPasswordReset(email: normalizedEmail)
            recoveryEmail = normalizedEmail
            recoveryAvailableAt = .now.addingTimeInterval(60)
        }
    }

    @discardableResult
    func confirmPasswordReset(email: String, code: String, password: String) async -> Bool {
        return await perform {
            let normalizedEmail = Self.normalizedEmail(email)
            try await auth.confirmPasswordReset(
                email: normalizedEmail,
                code: code,
                newPassword: password
            )
            suggestedEmail = normalizedEmail
            recoveryEmail = nil
            recoveryAvailableAt = nil
            pendingConfirmationEmail = nil
            resendAvailableAt = nil
            phase = .signedOut(.authentication(.passwordReset))
        }
    }

    @discardableResult
    func updateProfile(_ input: ProfileInput, avatarJPEGData: Data? = nil) async -> Bool {
        guard let id = authenticatedProfile?.id else { return false }
        return await perform {
            let profile = try await saveProfile(input, avatarJPEGData: avatarJPEGData)
            guard authenticatedProfile?.id == id else { throw CancellationError() }
            phase = .authenticated(profile)
        }
    }

    @discardableResult
    func saveOnboardingProfile(_ input: ProfileInput, avatarJPEGData: Data? = nil) async -> Bool {
        guard case .onboarding = phase else { return false }
        return await perform {
            let profile = try await saveProfile(input, avatarJPEGData: avatarJPEGData)
            guard case .onboarding = phase else { throw CancellationError() }
            onboardingProfile = profile
        }
    }

    func finishOnboarding() {
        guard case .onboarding = phase, let profile = onboardingProfile else { return }
        errorMessage = nil
        onboardingProfile = nil
        phase = .authenticated(profile)
    }

    func refreshCurrentProfile() async {
        // A background count refresh must never block or overwrite an edit.
        guard let previous = authenticatedProfile, !isWorking,
              let profile = try? await profiles.currentProfile(),
              !Task.isCancelled, !isWorking, authenticatedProfile == previous,
              profile.id == previous.id else { return }
        phase = .authenticated(profile)
    }

    func ensureFreshSession() async {
        // Opening Mail to retrieve a code backgrounds 5Q. There is no session to
        // refresh yet, and a missing token must not discard the verification UI.
        switch phase {
        case .authenticated, .onboarding: break
        default: return
        }
        let id = sessionID
        do {
            if await credentials.accessToken() != nil { return }
            try await rotateRefreshTokenWithBackoff(for: id)
        } catch is CancellationError {
            return
        } catch {
            guard sessionID == id, !Task.isCancelled else { return }
            if Self.isRetryableRefreshError(error) {
                scheduleRefreshAttempt(after: 60)
            } else {
                await signOut()
            }
        }
    }

    func signOut() async {
        sessionID = UUID()
        restoreRetryTask?.cancel()
        restoreRetryTask = nil
        refreshTask?.cancel()
        let refreshToken = try? await credentials.storedRefreshToken()
        try? await credentials.clear()
        onboardingProfile = nil
        suggestedEmail = ""
        pendingConfirmationEmail = nil
        recoveryEmail = nil
        recoveryAvailableAt = nil
        resendAvailableAt = nil
        errorMessage = nil
        phase = .signedOut(.welcome)
        if let refreshToken { try? await auth.revoke(refreshToken: refreshToken) }
    }

    func clearError() { errorMessage = nil }

    func showConfirmation(email: String) {
        let normalizedEmail = Self.normalizedEmail(email)
        guard !normalizedEmail.isEmpty else { return }
        if pendingConfirmationEmail != normalizedEmail { resendAvailableAt = nil }
        pendingConfirmationEmail = normalizedEmail
        suggestedEmail = normalizedEmail
        errorMessage = nil
        phase = .awaitingConfirmation(email: normalizedEmail)
    }

    func cancelConfirmation() {
        errorMessage = nil
        phase = .signedOut(.authentication(nil))
    }

    private func finishConfirmation(email: String) {
        suggestedEmail = email
        pendingConfirmationEmail = nil
        resendAvailableAt = nil
        phase = .signedOut(.authentication(.emailVerified))
    }

    private func handleRestoreFailure(_ error: Error) async {
        if Self.isTerminalAuthenticationError(error) {
            try? await credentials.clear()
            phase = .signedOut(.welcome)
        } else {
            phase = .restoring
            errorMessage = "Check your connection. We’ll keep trying to load your profile."
            scheduleRestoreRetry(after: 15)
        }
    }

    private func loadProfileAfterAuthentication(for id: UUID) async throws {
        guard sessionID == id else { return }
        let profile: Profile?
        do {
            profile = try await profiles.currentProfile()
        } catch let error as APITransportError {
            // The first read can time out while the database resumes. Retry the
            // read once with the installed credentials before showing Try Again.
            switch error {
            case .transport:
                break
            case .api(let status, let detail) where (500...599).contains(status) && detail.retryable:
                break
            default:
                throw error
            }
            guard sessionID == id else { return }
            try await Task.sleep(for: .milliseconds(500))
            guard sessionID == id else { return }
            profile = try await profiles.currentProfile()
        }
        guard let tokens = await credentials.tokens(), sessionID == id else { return }
        scheduleRefresh(for: tokens)
        if let profile {
            onboardingProfile = nil
            phase = .authenticated(profile)
        } else {
            onboardingProfile = nil
            phase = .onboarding
        }
    }

    private func saveProfile(_ input: ProfileInput, avatarJPEGData: Data?) async throws -> Profile {
        let id = sessionID
        let cachedAvatar = (authenticatedProfile ?? onboardingProfile)?.avatarURL
        let prepared = try await preparedProfileInput(input, avatarJPEGData: avatarJPEGData)
        guard id == sessionID, !Task.isCancelled else { throw CancellationError() }
        let profile: Profile
        do {
            profile = try await profiles.saveCurrentProfile(prepared)
        } catch APITransportError.api(409, let detail)
            where detail.code == "stale_avatar_upload" && avatarJPEGData == nil
                && !input.removeAvatar && input.avatarURL != nil && input.avatarURL == cachedAvatar {
            guard id == sessionID, !Task.isCancelled else { throw CancellationError() }
            // Older servers clear omitted pictures. Only the explicit conflict
            // tells us this server can preserve a newer photo on a text edit.
            profile = try await profiles.saveCurrentProfile(ProfileInput(
                handle: input.handle, displayName: input.displayName, bio: input.bio,
                contactNameDiscoverable: input.contactNameDiscoverable
            ))
        }
        guard id == sessionID else { throw CancellationError() }
        return profile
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
                self?.restoreRetryTask = nil
                await self?.restore()
            } catch {}
        }
    }

    private func scheduleRefreshAttempt(after delay: TimeInterval) {
        refreshTask?.cancel()
        let id = sessionID
        refreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                try await self?.rotateRefreshTokenWithBackoff(for: id)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self, self.sessionID == id else { return }
                if Self.isRetryableRefreshError(error) {
                    self.scheduleRefreshAttempt(after: 60)
                } else {
                    await self.signOut()
                }
            }
        }
    }

    private func rotateRefreshTokenWithBackoff(for id: UUID) async throws {
        let delays: [TimeInterval] = [0, 2, 10, 30]
        for (index, delay) in delays.enumerated() {
            if delay > 0 {
                try await Task.sleep(for: .seconds(delay))
            }
            do {
                guard sessionID == id else { return }
                try await rotateRefreshToken(for: id)
                return
            } catch {
                guard sessionID == id else { return }
                guard index < delays.count - 1,
                      Self.isRetryableRefreshError(error)
                else {
                    throw error
                }
            }
        }
    }

    private func rotateRefreshToken(for id: UUID) async throws {
        while refreshingSessionID == id {
            try await Task.sleep(for: .milliseconds(100))
            guard sessionID == id else { return }
        }
        refreshingSessionID = id
        defer { if refreshingSessionID == id { refreshingSessionID = nil } }
        let stored = try await credentials.storedRefreshToken()
        guard sessionID == id else { return }
        guard let refreshToken = stored else {
            phase = .signedOut(.welcome)
            return
        }
        let tokens = try await auth.refresh(refreshToken: refreshToken)
        try Task.checkCancellation()
        guard try await credentials.storedRefreshToken() == refreshToken, sessionID == id else { return }
        try await credentials.install(tokens)
        guard sessionID == id else { return }
        scheduleRefresh(for: tokens)
    }

    static func normalizedEmail(_ email: String) -> String {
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
        if case APITransportError.api(401, _) = error { return true }
        guard case .actionFailed(let code, _) = error as? CognitoAuthError else {
            return false
        }
        return code.contains("NotAuthorized") || code.contains("UserNotFound")
            || code == "RefreshTokenReuseException"
    }

    @discardableResult
    private func perform(_ operation: () async throws -> Void) async -> Bool {
        guard !isWorking else { return false }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            try await operation()
            return errorMessage == nil
        } catch is CancellationError {
            return false
        } catch {
            errorMessage = Self.userMessage(for: error)
            return false
        }
    }

    static func userMessage(for error: Error) -> String {
        if error is ProfileImageUploadError {
            return "We couldn’t upload your photo. Check your connection and try again."
        }
        if let transport = error as? APITransportError {
            switch transport {
            case .api(_, let detail): return detail.message
            case .authenticationRequired: return "Please sign in again."
            case .transport: return "Check your connection and try again."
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
            case "InvalidEmailRoleAccessPolicyException":
                return "5Q can’t send email right now. Please try again later."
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
