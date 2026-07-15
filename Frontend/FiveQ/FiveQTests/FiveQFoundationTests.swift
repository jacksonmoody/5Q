import Contacts
import FiveQData
import FiveQDomain
import FiveQMedia
import Foundation
import ImageIO
import Testing
import UIKit
@testable import FiveQ

@MainActor
@Test("The app shell exposes the four focused tabs")
func appShellDefinesFourTabs() {
    #expect(AppTab.allCases == [.home, .ask, .inbox, .me])
}

@MainActor
@Test("Registration validation matches the deployed Cognito policy")
func registrationValidationMatchesCognito() {
    #expect(RegistrationPasswordPolicy.isValid("CorrectHorse1!"))
    #expect(!RegistrationPasswordPolicy.isValid("abcdefghijkl"))
    #expect(!RegistrationPasswordPolicy.isValid("ABCDEFGHIJK1"))
    #expect(!RegistrationPasswordPolicy.isValid("NoNumberHere!"))
    #expect(!RegistrationPasswordPolicy.isValid("NoSymbolHere1"))
    #expect(EmailAddressValidation.isValid("person@example.com"))
    #expect(!EmailAddressValidation.isValid("not-an-email"))
}

@MainActor
@Test("Cognito failures have actionable user messages")
func cognitoFailuresHaveActionableMessages() {
    let passwordMessage = SessionController.userMessage(for: CognitoAuthError.actionFailed(
        code: "InvalidPasswordException",
        message: "Password did not conform with policy."
    ))
    #expect(passwordMessage.contains("uppercase"))
    #expect(passwordMessage.contains("symbol"))

    let existingAccountMessage = SessionController.userMessage(
        for: CognitoAuthError.actionFailed(code: "UsernameExistsException")
    )
    #expect(existingAccountMessage.contains("sign in"))

    let deliveryMessage = SessionController.userMessage(
        for: CognitoAuthError.actionFailed(code: "LimitExceededException")
    )
    #expect(deliveryMessage.contains("email"))
}

@MainActor
@Test("Profile editor validation mirrors the public profile contract")
func profileEditorValidationMatchesContract() {
    #expect(ProfileEditorValidation.isHandleValid("fiveq_member"))
    #expect(!ProfileEditorValidation.isHandleValid("ab"))
    #expect(!ProfileEditorValidation.isHandleValid("not allowed"))
    #expect(!ProfileEditorValidation.isHandleValid("name-with-dash"))
    #expect(ProfileEditorValidation.isDisplayNameValid("FiveQ Member"))
    #expect(!ProfileEditorValidation.isDisplayNameValid("   "))
    #expect(ProfileEditorValidation.isBioValid(String(repeating: "a", count: 280)))
    #expect(!ProfileEditorValidation.isBioValid(String(repeating: "a", count: 281)))
}

@MainActor
@Test("Profile pictures are normalized to a bounded square JPEG")
func profilePicturesAreNormalized() throws {
    let source = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 600)).pngData {
        UIColor.systemPurple.setFill()
        $0.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
    }
    let sourceURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(UUID().uuidString).png")
    try source.write(to: sourceURL, options: .atomic)
    defer { try? FileManager.default.removeItem(at: sourceURL) }

    let jpeg = try ProfileImageProcessor.makeJPEG(from: sourceURL)
    let imageSource = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))

    #expect(image.width == ProfileImageProcessor.outputPixelSize)
    #expect(image.height == ProfileImageProcessor.outputPixelSize)
    #expect(jpeg.count <= ProfileImageProcessor.maximumByteCount)
}

@MainActor
@Test("Email confirmation returns to sign in with a success callout")
func confirmationPreservesSuccessContext() async throws {
    let dependencies = try AppDependencies.mock(includeCurrentProfile: false)
    let session = SessionController(dependencies: dependencies)

    await session.signUp(email: "new@fiveq.app", password: "CorrectHorse1!")
    await session.confirmSignUp(email: "new@fiveq.app", code: "123456")

    guard case .signedOut(let context) = session.phase else {
        Issue.record("Expected a signed-out authentication context")
        return
    }
    #expect(context == .authentication(.emailVerified))
    #expect(context.callout?.message.contains("Sign in") == true)
    #expect(AuthFlowView.mode(after: context.callout, currentMode: .register) == .signIn)
    #expect(session.suggestedEmail == "new@fiveq.app")
}

@MainActor
@Test("Password reset returns to sign in with a success callout")
func passwordResetPreservesSuccessContext() async throws {
    let dependencies = try AppDependencies.mock(includeCurrentProfile: false)
    let session = SessionController(dependencies: dependencies)

    await session.confirmPasswordReset(
        email: "member@fiveq.app",
        code: "123456",
        password: "NewCorrectHorse1!"
    )

    guard case .signedOut(let context) = session.phase else {
        Issue.record("Expected a signed-out authentication context")
        return
    }
    #expect(context == .authentication(.passwordReset))
    #expect(context.callout?.message == "Password reset. Sign in below with your new credentials.")
    #expect(AuthFlowView.mode(after: context.callout, currentMode: .register) == .signIn)
    #expect(session.suggestedEmail == "member@fiveq.app")
}

@MainActor
@Test("Finding people remains part of onboarding before authentication finishes")
func onboardingDefersAuthenticationUntilPeopleStepFinishes() async throws {
    let dependencies = try AppDependencies.mock(includeCurrentProfile: false)
    let session = SessionController(dependencies: dependencies)

    await session.signIn(email: "new@fiveq.app", password: "CorrectHorse1!")
    guard case .onboarding = session.phase else {
        Issue.record("Expected profile onboarding after first sign in")
        return
    }

    await session.saveOnboardingProfile(
        ProfileInput(
            handle: "new_member",
            displayName: "New Member"
        ),
        avatarJPEGData: Data([0xFF, 0xD8, 0xFF, 0xD9])
    )

    #expect(session.onboardingProfile?.handle == "new_member")
    #expect(session.onboardingProfile?.avatarURL != nil)
    guard case .onboarding = session.phase else {
        Issue.record("Saving the profile should not skip people discovery")
        return
    }

    session.finishOnboarding()
    guard case .authenticated(let profile) = session.phase else {
        Issue.record("Expected authentication after onboarding finishes")
        return
    }
    #expect(profile.handle == "new_member")
}

@MainActor
@Test("People discovery reveals Continue only after lookup can resolve")
func peopleDiscoveryGatesOnboardingContinuation() {
    #expect(!PeopleSuggestionsModel.canContinueOnboarding(
        phase: .idle,
        authorizationStatus: .notDetermined
    ))
    #expect(!PeopleSuggestionsModel.canContinueOnboarding(
        phase: .loading,
        authorizationStatus: .authorized
    ))
    #expect(PeopleSuggestionsModel.canContinueOnboarding(
        phase: .loaded,
        authorizationStatus: .authorized
    ))
    #expect(PeopleSuggestionsModel.canContinueOnboarding(
        phase: .emptyContacts,
        authorizationStatus: .authorized
    ))
    #expect(PeopleSuggestionsModel.canContinueOnboarding(
        phase: .emptyMatches,
        authorizationStatus: .authorized
    ))
    #expect(PeopleSuggestionsModel.canContinueOnboarding(
        phase: .failed("Unavailable"),
        authorizationStatus: .authorized
    ))
    #expect(PeopleSuggestionsModel.canContinueOnboarding(
        phase: .idle,
        authorizationStatus: .denied
    ))
    #expect(PeopleSuggestionsModel.canContinueOnboarding(
        phase: .idle,
        authorizationStatus: .restricted
    ))
}

@MainActor
@Test("Playback sound starts muted and remembers the user's choice")
func playbackSoundPreferencePersists() {
    let suiteName = "FiveQTests.PlaybackSound.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let initial = PlaybackSoundPreference(defaults: defaults)
    #expect(initial.isMuted)
    initial.toggle()
    #expect(!initial.isMuted)
    #expect(!PlaybackSoundPreference(defaults: defaults).isMuted)
}

@MainActor
@Test("Ambiguous engagement retries reuse the same mutation key")
func engagementRetryReusesMutationIdentity() async throws {
    let probe = AmbiguousShareProbe()
    let reelID = UUID()
    let idempotencyKey = UUID()

    let result = try await EngagementRetry.once {
        try await probe.recordShare(reelID: reelID, idempotencyKey: idempotencyKey)
    }

    #expect(result.reelID == reelID)
    let keys = await probe.keys
    #expect(keys == [idempotencyKey, idempotencyKey])
}

@MainActor
@Test("An optimistic like rolls back when persistence fails")
func optimisticLikeRollsBack() async {
    let reel = engagementTestReel()
    let suiteName = "FiveQTests.Like.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let model = FeedModel(
        repository: InMemoryFiveQRepository(),
        engagement: FailingEngagementRepository(),
        playback: PlaybackCoordinator(),
        soundPreference: PlaybackSoundPreference(defaults: defaults)
    )
    model.reels = [reel]

    await model.toggleLike(reelID: reel.id)

    #expect(model.reels.first?.viewerHasLiked == false)
    #expect(model.reels.first?.likeCount == 4)
    #expect(model.pendingLikeReelIDs.isEmpty)
    #expect(model.message?.contains("could not be saved") == true)
}

private func engagementTestReel() -> Reel {
    Reel(
        id: UUID(uuidString: "D62CE517-CF82-45BE-8A42-D99B3986D178")!,
        author: ProfileSummary(id: UUID(), handle: "author", displayName: "Author"),
        chapters: [],
        media: ReelMedia(
            url: URL(string: "https://media.example.com/video.mp4")!,
            durationMilliseconds: 1_000,
            coverFrameMilliseconds: 0
        ),
        likeCount: 4,
        commentCount: 2,
        uniqueViewCount: 10,
        shareCount: 1,
        viewerHasLiked: false,
        publishedAt: .now
    )
}

private actor AmbiguousShareProbe {
    private(set) var keys: [UUID] = []

    func recordShare(reelID: UUID, idempotencyKey: UUID) throws -> ReelShareResult {
        keys.append(idempotencyKey)
        if keys.count == 1 {
            throw APITransportError.transport("Ambiguous response")
        }
        return ReelShareResult(reelID: reelID, shareCount: 1)
    }
}

private enum EngagementTestError: Error {
    case rejected
}

private actor FailingEngagementRepository: EngagementRepository {
    func setLiked(
        reelID: UUID,
        liked: Bool,
        idempotencyKey: UUID
    ) async throws -> ReelLikeResult {
        throw EngagementTestError.rejected
    }

    func comments(
        reelID: UUID,
        cursor: String?,
        limit: Int
    ) async throws -> CursorPage<ReelComment> {
        CursorPage(items: [], nextCursor: nil)
    }

    func addComment(
        reelID: UUID,
        text: String,
        idempotencyKey: UUID
    ) async throws -> ReelComment {
        throw EngagementTestError.rejected
    }

    func recordView(reelID: UUID) async throws -> ReelViewResult {
        throw EngagementTestError.rejected
    }

    func recordShare(
        reelID: UUID,
        idempotencyKey: UUID
    ) async throws -> ReelShareResult {
        throw EngagementTestError.rejected
    }
}
