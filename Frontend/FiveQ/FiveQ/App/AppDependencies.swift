import FiveQData
import FiveQDomain
import FiveQMedia
import Foundation

@MainActor
struct AppDependencies {
    let configuration: APIConfiguration
    let cognitoConfiguration: CognitoConfiguration
    let credentials: CredentialVault
    let auth: any AuthRepository
    let repository: any FiveQRepository
    var likes = ReelLikes()
    var persistence: LocalPersistenceController
    let mediaFiles: LocalMediaFileStore
    let uploads: BackgroundUploadCoordinator
    let compositionBuilder: MediaCompositionBuilder
    let mediaExporter: MediaExporter
    let videoImporter: LocalVideoImporter
    let playback: PlaybackCoordinator
    let soundPreference: PlaybackSoundPreference
    let camera: CameraCaptureService
    let push: PushRegistrationController
    let isMock: Bool

    static func production() throws -> Self {
        let credentials = CredentialVault()
        let api = URLSessionAPIClient(
            configuration: .production,
            credentials: credentials
        )
        let repositories = RESTRepository(api: api)
        let soundPreference = PlaybackSoundPreference()
        let playback = PlaybackCoordinator()
        playback.setMuted(soundPreference.isMuted)
        let persistence = try LocalPersistenceController()
        let resolver = RootedLocalMediaResolver(rootDirectory: persistence.mediaRoot)
        #if DEBUG
        let pushEnvironment: DeviceInstallationInput.Environment = .sandbox
        #else
        let pushEnvironment: DeviceInstallationInput.Environment = .production
        #endif
        return Self(
            configuration: .production,
            cognitoConfiguration: .production,
            credentials: credentials,
            auth: CognitoAuthRepository(configuration: .production),
            repository: repositories,
            persistence: persistence,
            mediaFiles: LocalMediaFileStore(root: persistence.mediaRoot),
            uploads: try BackgroundUploadCoordinator(
                sessionIdentifier: FiveQBackground.uploadSessionIdentifier
            ),
            compositionBuilder: MediaCompositionBuilder(mediaResolver: resolver, musicResolver: BundledMusicLibrary.shared),
            mediaExporter: MediaExporter(),
            videoImporter: LocalVideoImporter(mediaRoot: persistence.mediaRoot),
            playback: playback,
            soundPreference: soundPreference,
            camera: CameraCaptureService(),
            push: PushRegistrationController(
                profiles: repositories,
                environment: pushEnvironment
            ),
            isMock: false
        )
    }

    static func mock(includeCurrentProfile: Bool = true) throws -> Self {
        let credentials = CredentialVault.ephemeral()
        let previewMovie = ProcessInfo.processInfo.environment["FIVEQ_TEST_VIDEO"]
            .map { URL(fileURLWithPath: $0) }
        let repository = InMemoryFiveQRepository(
            includeCurrentProfile: includeCurrentProfile, previewMovie: previewMovie
        )
        let soundPreference = PlaybackSoundPreference(defaults: .init(suiteName: UUID().uuidString)!)
        let playback = PlaybackCoordinator(previewMovie: previewMovie)
        playback.setMuted(soundPreference.isMuted)
        let persistence = try LocalPersistenceController(inMemory: true)
        let resolver = RootedLocalMediaResolver(rootDirectory: persistence.mediaRoot)
        return Self(
            configuration: .mock,
            cognitoConfiguration: .production,
            credentials: credentials,
            auth: InMemoryAuthRepository(),
            repository: repository,
            persistence: persistence,
            mediaFiles: LocalMediaFileStore(root: persistence.mediaRoot),
            uploads: try BackgroundUploadCoordinator(
                sessionIdentifier: FiveQBackground.uploadSessionIdentifier
            ),
            compositionBuilder: MediaCompositionBuilder(mediaResolver: resolver, musicResolver: BundledMusicLibrary.shared),
            mediaExporter: MediaExporter(),
            videoImporter: LocalVideoImporter(mediaRoot: persistence.mediaRoot),
            playback: playback,
            soundPreference: soundPreference,
            camera: CameraCaptureService(),
            push: PushRegistrationController(
                profiles: repository,
                environment: .sandbox
            ),
            isMock: true
        )
    }
}

#if DEBUG && targetEnvironment(simulator)
extension AppDependencies {
    /// Allows the UI tests to start with imported clips without depending on the simulator's photo library.
    func installCreatorDraft(for profileID: UUID) async throws {
        guard isMock, let path = ProcessInfo.processInfo.environment["FIVEQ_TEST_VIDEO"] else { return }
        let video = try await videoImporter.importVideo(from: URL(fileURLWithPath: path))
        let asker = ProfileSummary(id: UUID(), handle: "maya", displayName: "Maya")
        let fullSource = ProcessInfo.processInfo.arguments.contains("-fiveq-full-source-draft")
        var inboxQuestion: Question?
        if ProcessInfo.processInfo.arguments.contains("-fiveq-test-publish") {
            inboxQuestion = try await repository.answerableQuestions(cursor: nil, limit: 1).items.first
            guard inboxQuestion != nil else { throw PreviewRepositoryError.notFound }
        }
        let questions = ["Where do you go to unwind?", "What sound takes you there?"]
        let chapters = questions.prefix(fullSource ? 1 : questions.count).enumerated().map { index, question in
            let pending = index == 0 ? inboxQuestion : nil
            return EditChapter(
                questionID: pending?.id ?? UUID(),
                questionText: pending?.text ?? question,
                asker: pending?.asker ?? asker,
                clip: ClipEdit(
                    source: video.reference,
                    trimStartMilliseconds: index * 3_000,
                    trimEndMilliseconds: fullSource ? video.durationMilliseconds : (index + 1) * 3_000,
                    sourceDurationMilliseconds: video.durationMilliseconds
                )
            )
        }
        try persistence.scoped(to: profileID).save(recipe: EditRecipe(chapters: chapters))
    }
}
#endif
