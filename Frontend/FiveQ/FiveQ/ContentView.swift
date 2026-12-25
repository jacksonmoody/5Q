import Combine
import FiveQDesign
import FiveQDomain
import SwiftData
import SwiftUI

@MainActor
struct ContentView: View {
    let dependencies: AppDependencies
    let configurationError: String?
    @State private var session: SessionController
    @State private var signedInDependencies: AppDependencies?
    @State private var peopleSuggestions: PeopleSuggestionsModel
    @State private var pendingDeepLink: URL?
    @Environment(\.scenePhase) private var scenePhase

    init(dependencies: AppDependencies, configurationError: String? = nil) {
        self.dependencies = dependencies
        self.configurationError = configurationError
        _session = State(initialValue: SessionController(dependencies: dependencies))
        _peopleSuggestions = State(
            initialValue: PeopleSuggestionsModel(repository: dependencies.repository)
        )
        _pendingDeepLink = State(initialValue: nil)
    }

    var body: some View {
        Group {
            if let configurationError {
                FiveQEmptyStateView(
                    title: "5Q Needs Attention",
                    message: configurationError,
                    systemImage: "wrench.and.screwdriver"
                )
            } else {
                switch session.phase {
                case .restoring:
                    if let message = session.errorMessage {
                        VStack(spacing: FiveQSpacing.medium) {
                            FiveQEmptyStateView(
                                title: "Reconnecting to 5Q",
                                message: message,
                                systemImage: "wifi.exclamationmark"
                            )
                            Button("Try Again") { Task { await session.restore() } }
                                .fiveQPrimaryAction()
                                .accessibilityIdentifier("restore.retry")
                            Button("Sign Out", role: .destructive) {
                                Task { await session.signOut() }
                            }
                            .accessibilityIdentifier("restore.signOut")
                        }
                        .padding()
                        .disabled(session.isWorking)
                    } else {
                        FiveQDelayedProgress("Restoring session")
                    }
                case .signedOut(let context):
                    SignedOutFlowView(session: session, context: context)
                        .fiveQHorizontalControls()
                case .awaitingConfirmation(let email):
                    ConfirmationView(session: session, email: email)
                        .fiveQHorizontalControls()
                case .onboarding:
                    OnboardingView(
                        session: session,
                        suggestions: peopleSuggestions,
                        push: dependencies.push
                    )
                    .fiveQHorizontalControls()
                case .authenticated(let profile):
                    // Never construct a creator or recover uploads with an
                    // unscoped store, even for the first frame after sign-in.
                    if let signedInDependencies,
                       signedInDependencies.persistence.ownerProfileID == profile.id {
                        MainTabView(
                            dependencies: signedInDependencies,
                            session: session,
                            peopleSuggestions: peopleSuggestions,
                            pendingDeepLink: $pendingDeepLink
                        )
                        .id(profile.id)
                    } else {
                        FiveQDelayedProgress("Opening Home")
                    }
                case .failedConfiguration(let message):
                    FiveQEmptyStateView(
                        title: "Error",
                        message: message,
                        systemImage: "wrench.and.screwdriver"
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FiveQColor.canvas.ignoresSafeArea())
        .tint(FiveQColor.action)
        .task {
            guard configurationError == nil else { return }
            #if DEBUG && targetEnvironment(simulator)
            if dependencies.isMock && ProcessInfo.processInfo.arguments.contains("-fiveq-social-tests") {
                await session.signIn(email: "review@example.com", password: UUID().uuidString)
                if ProcessInfo.processInfo.arguments.contains("-fiveq-creator-draft"),
                   let profileID = session.authenticatedProfile?.id {
                    try? await dependencies.installCreatorDraft(for: profileID)
                }
                return
            }
            #endif
            await session.restore()
            await session.ensureFreshSession()
        }
        .task(id: signedInDependencies?.persistence.ownerProfileID) {
            guard let signedInDependencies else { return }
            let lifecycle = PublishLifecycleController(dependencies: signedInDependencies)
            async let uploads: Void = lifecycle.monitorUploadEvents()
            await lifecycle.monitorRecovery()
            await uploads
        }
        .task {
            if pendingDeepLink == nil {
                pendingDeepLink = FiveQAppDelegate.consumePendingDeepLink()
            }
        }
        .onOpenURL { pendingDeepLink = $0 }
        .onReceive(NotificationCenter.default.publisher(for: .fiveQDeepLinkReceived)) {
            pendingDeepLink = $0.object as? URL
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, configurationError == nil else { return }
            peopleSuggestions.refreshAuthorization()
            let profileID = session.authenticatedProfile?.id
            Task {
                await session.ensureFreshSession()
                guard let profileID, session.authenticatedProfile?.id == profileID else { return }
                await dependencies.push.refreshOnForeground()
            }
        }
        .onChange(of: session.authenticatedProfile?.id, initial: true) { oldID, newID in
            guard signedInDependencies?.persistence.ownerProfileID != newID else { return }
            if oldID != nil { peopleSuggestions.reset() }
            signedInDependencies?.persistence.endSession()
            signedInDependencies = newID.map { profileID in
                var scoped = dependencies
                scoped.persistence = dependencies.persistence.scoped(to: profileID)
                scoped.likes = ReelLikes()
                return scoped
            }
            // Presenting a full-screen editor or video can hide the tabs.
            // Only an account change should attach or detach the installation.
            Task {
                guard session.authenticatedProfile?.id == newID else { return }
                await dependencies.push.setAuthenticated(newID != nil)
            }
        }
    }
}

@MainActor
private struct MainTabView: View {
    let dependencies: AppDependencies
    let session: SessionController
    let peopleSuggestions: PeopleSuggestionsModel
    @Binding var pendingDeepLink: URL?

    @State private var selectedTab = AppTab.home
    @State private var homeRouter = TabRouter()
    @State private var askRouter = TabRouter()
    @State private var answerRouter = TabRouter()
    @State private var meRouter = TabRouter()

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("Home", systemImage: AppTab.home.systemImage, value: AppTab.home) {
                tabStack(tab: .home, router: homeRouter) {
                    FeedView(
                        dependencies: dependencies,
                        openAsk: {
                            askRouter.reset()
                            selectedTab = .ask
                        }
                    )
                }
            }
            Tab("Ask", systemImage: AppTab.ask.systemImage, value: AppTab.ask) {
                tabStack(tab: .ask, router: askRouter) {
                    AskView(
                        dependencies: dependencies,
                        suggestions: peopleSuggestions
                    )
                }
            }
            Tab("Answer", systemImage: AppTab.answer.systemImage, value: AppTab.answer) {
                tabStack(tab: .answer, router: answerRouter) {
                    CreatorView(draftID: nil, viewer: session.authenticatedProfile?.summary, dependencies: dependencies)
                }
            }
            Tab("Me", systemImage: AppTab.me.systemImage, value: AppTab.me) {
                tabStack(tab: .me, router: meRouter) {
                    MeView(session: session, dependencies: dependencies)
                }
            }
        }
        .overlay(alignment: .top) {
            PublishNotifications(dependencies: dependencies)
        }
        .task { consumePendingDeepLinkIfNeeded() }
        .onChange(of: pendingDeepLink) { _, _ in consumePendingDeepLinkIfNeeded() }
        .onChange(of: session.authenticatedProfile?.id) { oldID, newID in
            guard oldID != newID else { return }
            allRouters.forEach { $0.reset() }
            selectedTab = .home
        }
        .task { await session.ensureFreshSession() }
    }

    @ViewBuilder
    private func tabStack<Root: View>(
        tab: AppTab,
        router: TabRouter,
        @ViewBuilder root: () -> Root
    ) -> some View {
        @Bindable var router = router
        NavigationStack(path: $router.path) {
            root()
                .navigationDestination(for: FiveQRoute.self) { destination in
                    destinationView(destination)
                }
        }
        .environment(router)
        .sheet(item: $router.sheet) { sheet in
            sheetView(sheet)
                .fiveQHorizontalControls()
                .environment(router)
        }
        .accessibilityIdentifier("\(tab.rawValue).root")
    }

    @ViewBuilder
    private func destinationView(_ route: FiveQRoute) -> some View {
        switch route {
        case .profile(let id):
            ProfileDetailView(
                profileID: id,
                viewerProfileID: session.authenticatedProfile?.id,
                dependencies: dependencies
            )
        case .followers(let id):
            ProfileConnectionsView(
                profileID: id,
                kind: .followers,
                dependencies: dependencies
            )
        case .following(let id):
            ProfileConnectionsView(
                profileID: id,
                kind: .following,
                dependencies: dependencies
            )
        case .reel(let id):
            ReelDetailView(
                reelID: id,
                viewerProfileID: session.authenticatedProfile?.id,
                dependencies: dependencies
            )
        case .question(let id):
            CreatorView(
                draftID: nil,
                highlightedQuestionID: id,
                viewer: session.authenticatedProfile?.summary,
                dependencies: dependencies
            )
        case .creator(let id):
            CreatorView(draftID: id, viewer: session.authenticatedProfile?.summary, dependencies: dependencies)
        case .settings:
            MeView(session: session, dependencies: dependencies)
        }
    }

    @ViewBuilder
    private func sheetView(_ sheet: AppSheet) -> some View {
        switch sheet {
        case .ask(let recipient, let sourceChapterID):
            QuestionComposerView(
                recipient: recipient,
                sourceChapterID: sourceChapterID,
                repository: dependencies.repository
            )
        case .editProfile:
            EditProfileView(session: session, push: dependencies.push)
        }
    }

    private var allRouters: [TabRouter] {
        [homeRouter, askRouter, answerRouter, meRouter]
    }

    private func router(for tab: AppTab) -> TabRouter {
        switch tab {
        case .home: homeRouter
        case .ask: askRouter
        case .answer: answerRouter
        case .me: meRouter
        }
    }

    private func route(url: URL) {
        guard let resolution = DeepLinkResolution(url: url) else { return }
        selectedTab = resolution.tab
        router(for: resolution.tab).navigate(to: resolution.route)
    }

    private func consumePendingDeepLinkIfNeeded() {
        guard let url = pendingDeepLink else { return }
        pendingDeepLink = nil
        route(url: url)
    }
}

extension View {
    // Sheets and account setup have no side tabs. Keep their controls horizontal
    // so the Duo reserves space above the content instead of along one edge.
    @ViewBuilder
    func fiveQHorizontalControls() -> some View {
        if #available(iOS 27.1, *) {
            self.toolbarVerticalBehavior(.disabled)
        } else {
            self
        }
    }
}

#Preview("Signed Out") {
    let dependencies = try! AppDependencies.mock()
    return ContentView(dependencies: dependencies)
        .modelContainer(dependencies.persistence.container)
}
