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
    #expect(AppTab.allCases == [.home, .ask, .answer, .me])
}

@MainActor
@Test("Question links open Answer")
func questionLinksOpenAnswer() throws {
    let questionID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    let resolution = try #require(DeepLinkResolution(
        url: URL(string: "fiveq://questions/\(questionID)")!
    ))

    #expect(resolution.tab == .answer)
    #expect(resolution.route == .question(questionID))
}

@MainActor
@Test("Answer selection toggles questions and enforces the five-question limit")
func answerSelectionEnforcesFiveQuestionLimit() throws {
    let dependencies = try AppDependencies.mock()
    let model = CreatorModel(draftID: nil, dependencies: dependencies)
    let asker = ProfileSummary(
        id: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!,
        handle: "asker",
        displayName: "Asker"
    )
    let recipient = ProfileSummary(
        id: UUID(uuidString: "33333333-3333-4333-8333-333333333333")!,
        handle: "recipient",
        displayName: "Recipient"
    )
    let questions = (0 ..< 6).map { index in
        Question(
            id: UUID(),
            asker: asker,
            recipient: recipient,
            text: "Question \(index + 1)?",
            state: .pending,
            createdAt: .now,
            updatedAt: .now
        )
    }

    questions.forEach(model.toggle)

    #expect(model.selectedQuestionIDs.count == FiveQLimits.maximumQuestionsPerReel)
    #expect(!model.selectedQuestionIDs.contains(questions[5].id))
    #expect(model.message == CreatorModel.selectionLimitMessage)

    model.toggle(questions[0])
    #expect(model.selectedQuestionIDs.count == 4)
    #expect(model.message == nil)

    model.availableQuestions = questions
    #expect(model.createChapters())
    #expect(model.recipe.chapters.map(\.questionID) == questions[1 ... 4].map(\.id))
}

@MainActor
@Test("Deleting a saved draft removes it from persistence and the visible list")
func deletingSavedDraftRemovesItFromPersistenceAndList() throws {
    let dependencies = try AppDependencies.mock()
    let model = CreatorModel(draftID: nil, dependencies: dependencies)
    let deletedDraft = EditRecipe(id: creatorTestUUID(550))
    let retainedDraft = EditRecipe(id: creatorTestUUID(551))
    try dependencies.persistence.save(recipe: deletedDraft)
    try dependencies.persistence.save(recipe: retainedDraft)
    model.savedDrafts = [deletedDraft, retainedDraft]

    model.deleteDraft(deletedDraft)

    #expect(try dependencies.persistence.recipe(id: deletedDraft.id) == nil)
    #expect(try dependencies.persistence.recipe(id: retainedDraft.id) != nil)
    #expect(model.savedDrafts.map(\.id) == [retainedDraft.id])
    #expect(model.message == nil)
}

@MainActor
@Test("Recording advances through missing clips in chapter order")
func recordingAdvancesThroughMissingClips() throws {
    let dependencies = try AppDependencies.mock()
    let model = CreatorModel(draftID: nil, dependencies: dependencies)
    let chapters = [
        creatorTestChapter(index: 1, hasClip: false),
        creatorTestChapter(index: 2, hasClip: true),
        creatorTestChapter(index: 3, hasClip: false),
        creatorTestChapter(index: 4, hasClip: true),
    ]
    model.recipe = EditRecipe(
        id: creatorTestUUID(500),
        chapters: chapters
    )

    #expect(model.firstChapterNeedingRecordingID == chapters[0].id)
    #expect(model.nextChapterNeedingRecordingID(after: chapters[0].id) == chapters[2].id)
    #expect(model.nextChapterNeedingRecordingID(after: chapters[1].id) == chapters[2].id)
    #expect(model.nextChapterNeedingRecordingID(after: chapters[2].id) == nil)
    #expect(model.nextChapterNeedingRecordingID(after: creatorTestUUID(999)) == nil)

    #expect(model.updateChapter(id: chapters[0].id) {
        $0.clip = creatorTestClip(index: 1)
    })
    #expect(model.firstChapterNeedingRecordingID == chapters[2].id)

    #expect(model.updateChapter(id: chapters[2].id) {
        $0.clip = creatorTestClip(index: 3)
    })
    #expect(model.firstChapterNeedingRecordingID == nil)
}

@MainActor
@Test("Reordering chapters preserves question clip pairs and persists the recipe")
func reorderingChaptersPreservesQuestionClipPairs() throws {
    let dependencies = try AppDependencies.mock()
    let model = CreatorModel(draftID: nil, dependencies: dependencies)
    let recipeID = creatorTestUUID(600)
    let chapters = (1 ... 3).map {
        creatorTestChapter(index: $0, hasClip: true)
    }
    model.recipe = EditRecipe(id: recipeID, chapters: chapters)
    let clipPathByQuestionID = Dictionary(uniqueKeysWithValues: chapters.map {
        ($0.questionID, $0.clip!.source.relativePath)
    })

    model.move(from: IndexSet(integer: 0), to: 3)

    let expectedOrder = [chapters[1], chapters[2], chapters[0]]
    #expect(model.recipe.chapters.map(\.id) == expectedOrder.map(\.id))
    #expect(model.recipe.chapters.map(\.questionID) == expectedOrder.map(\.questionID))
    for chapter in model.recipe.chapters {
        #expect(chapter.clip?.source.relativePath == clipPathByQuestionID[chapter.questionID])
    }

    let storedRecipe = try dependencies.persistence.recipe(id: recipeID)
    let persisted = try #require(storedRecipe)
    #expect(persisted.id == model.recipe.id)
    #expect(persisted.version == model.recipe.version)
    #expect(persisted.chapters == model.recipe.chapters)
    #expect(persisted.chapters.map(\.id) == expectedOrder.map(\.id))
    for chapter in persisted.chapters {
        #expect(chapter.clip?.source.relativePath == clipPathByQuestionID[chapter.questionID])
    }
}

@MainActor
@Test("Updating a chapter persists its custom transition accent without changing neighbors")
func updatingChapterPersistsOnlyItsTransitionAccent() throws {
    let dependencies = try AppDependencies.mock()
    let model = CreatorModel(draftID: nil, dependencies: dependencies)
    let recipeID = creatorTestUUID(700)
    let chapters = (1 ... 3).map {
        creatorTestChapter(index: $0, hasClip: true)
    }
    let targetChapterID = chapters[1].id
    let customAccent = TransitionAccentColor(red: 196, green: 52, blue: 121)
    model.recipe = EditRecipe(id: recipeID, chapters: chapters)

    #expect(model.updateChapter(id: targetChapterID) {
        $0.transitionAccentColor = customAccent
    })

    #expect(model.recipe.chapters.map(\.transitionAccentColor) == [
        .fiveQBlue,
        customAccent,
        .fiveQBlue,
    ])

    let persistedRecipe = try dependencies.persistence.recipe(id: recipeID)
    let storedRecipe = try #require(persistedRecipe)
    #expect(storedRecipe.chapters.map(\.id) == chapters.map(\.id))
    #expect(storedRecipe.chapters.map(\.transitionAccentColor) == [
        .fiveQBlue,
        customAccent,
        .fiveQBlue,
    ])
}

@MainActor
@Test("Question links preselect an answerable question and explain unavailable links")
func questionLinksPreselectAnswerableQuestion() async throws {
    let dependencies = try AppDependencies.mock()
    let answerableID = UUID(uuidString: "6AD606D3-F175-4CE1-84DC-C3AD8F0348C1")!
    let answerableModel = CreatorModel(
        draftID: nil,
        highlightedQuestionID: answerableID,
        dependencies: dependencies
    )

    await answerableModel.load()

    #expect(answerableModel.selectedQuestionIDs == Set([answerableID]))
    #expect(answerableModel.message == nil)

    let selectedQuestion = try #require(
        answerableModel.availableQuestions.first { $0.id == answerableID }
    )
    answerableModel.toggle(selectedQuestion)
    await answerableModel.refresh()
    #expect(answerableModel.selectedQuestionIDs.isEmpty)
    await answerableModel.load()
    #expect(answerableModel.selectedQuestionIDs.isEmpty)

    let unavailableModel = CreatorModel(
        draftID: nil,
        highlightedQuestionID: UUID(),
        dependencies: dependencies
    )
    await unavailableModel.load()

    #expect(unavailableModel.selectedQuestionIDs.isEmpty)
    #expect(unavailableModel.message == CreatorModel.unavailableQuestionMessage)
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
@Test("Ask offers skipped discovery only while Contacts permission allows it")
func askContactVisibility() {
    for status: CNAuthorizationStatus in [.notDetermined, .authorized, .limited, .restricted, .denied] {
        #expect(!PeopleSuggestionsModel.shouldShowInAsk(
            attemptedBeforeVisit: true, authorizationStatus: status
        ))
        let eligible = status == .notDetermined || status == .authorized || status == .limited
        #expect(PeopleSuggestionsModel.shouldShowInAsk(
            attemptedBeforeVisit: false, authorizationStatus: status
        ) == eligible)
    }
}

@Test("Contact suggestions match normalized names and never suggest the viewer")
func contactSuggestionMatches() async throws {
    let repository = InMemoryFiveQRepository()
    let unknown = try #require(ContactNameHasher.hash("Unknown contact"))
    let ownName = try #require(ContactNameHasher.hash("FiveQ Member"))
    let friend = try #require(ContactNameHasher.hash("  CAMERA    Friend "))
    let noMatches = try await repository.matchContacts(nameHashes: [ownName, unknown])
    #expect(noMatches.items.isEmpty)
    let matches = try await repository.matchContacts(nameHashes: [ownName, friend, friend])
    #expect(matches.items.map(\.handle) == ["camera_friend"])
}

@MainActor
@Test("Trying people discovery persists that the Ask card should stay hidden")
func peopleDiscoveryAttemptPersists() throws {
    let suiteName = "FiveQTests.PeopleDiscovery.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let repository = InMemoryFiveQRepository()

    let initial = PeopleSuggestionsModel(repository: repository, defaults: defaults)
    #expect(!initial.hasAttemptedDiscovery)

    initial.recordDiscoveryAttempt()

    #expect(initial.hasAttemptedDiscovery)
    let restored = PeopleSuggestionsModel(repository: repository, defaults: defaults)
    #expect(restored.hasAttemptedDiscovery)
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

private func creatorTestUUID(_ value: Int) -> UUID {
    UUID(
        uuidString: "00000000-0000-4000-8000-\(String(format: "%012d", value))"
    )!
}

private func creatorTestClip(index: Int) -> ClipEdit {
    ClipEdit(
        source: LocalMediaReference(
            relativePath: "clips/chapter-\(index).mov",
            originalFilename: "chapter-\(index).mov"
        ),
        trimEndMilliseconds: index * 1_000,
        sourceDurationMilliseconds: index * 1_000,
        filter: index.isMultiple(of: 2) ? .warm : .cool
    )
}

private func creatorTestChapter(index: Int, hasClip: Bool) -> EditChapter {
    EditChapter(
        id: creatorTestUUID(index),
        questionID: creatorTestUUID(100 + index),
        questionText: "Question \(index)?",
        asker: ProfileSummary(
            id: creatorTestUUID(200 + index),
            handle: "asker_\(index)",
            displayName: "Asker \(index)"
        ),
        clip: hasClip ? creatorTestClip(index: index) : nil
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
