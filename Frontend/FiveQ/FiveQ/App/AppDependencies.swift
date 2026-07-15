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
    let persistence: LocalPersistenceController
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
            compositionBuilder: MediaCompositionBuilder(mediaResolver: resolver),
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
        let repository = InMemoryFiveQRepository(
            includeCurrentProfile: includeCurrentProfile
        )
        let soundPreference = PlaybackSoundPreference(defaults: .init(suiteName: UUID().uuidString)!)
        let playback = PlaybackCoordinator()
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
            compositionBuilder: MediaCompositionBuilder(mediaResolver: resolver),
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
