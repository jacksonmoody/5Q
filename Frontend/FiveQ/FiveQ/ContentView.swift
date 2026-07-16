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
    @State private var publishLifecycle: PublishLifecycleController
    @State private var peopleSuggestions: PeopleSuggestionsModel
    @State private var pendingDeepLink: URL?
    @Environment(\.scenePhase) private var scenePhase

    init(dependencies: AppDependencies, configurationError: String? = nil) {
        self.dependencies = dependencies
        self.configurationError = configurationError
        _session = State(initialValue: SessionController(dependencies: dependencies))
        _publishLifecycle = State(
            initialValue: PublishLifecycleController(dependencies: dependencies)
        )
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
                    FiveQLoadingView(message: "")
                case .signedOut(let context):
                    SignedOutFlowView(session: session, context: context)
                case .awaitingConfirmation(let email):
                    ConfirmationView(session: session, email: email)
                case .onboarding:
                    OnboardingView(
                        session: session,
                        suggestions: peopleSuggestions,
                        push: dependencies.push
                    )
                case .authenticated:
                    MainTabView(
                        dependencies: dependencies,
                        session: session,
                        peopleSuggestions: peopleSuggestions,
                        pendingDeepLink: $pendingDeepLink
                    )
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
            await session.restore()
            await session.ensureFreshSession()
        }
        .task {
            guard configurationError == nil else { return }
            await publishLifecycle.monitorUploadEvents()
        }
        .task {
            guard configurationError == nil else { return }
            await publishLifecycle.monitorRecovery()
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
            Task { await session.ensureFreshSession() }
        }
        .onChange(of: session.authenticatedProfile?.id) { oldID, newID in
            if oldID != nil, newID == nil { peopleSuggestions.reset() }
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
                        openAsk: { selectedTab = .ask }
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
                    CreatorView(draftID: nil, dependencies: dependencies)
                }
            }
            Tab("Me", systemImage: AppTab.me.systemImage, value: AppTab.me) {
                tabStack(tab: .me, router: meRouter) {
                    MeView(session: session, dependencies: dependencies)
                }
            }
        }
        .task { consumePendingDeepLinkIfNeeded() }
        .onChange(of: pendingDeepLink) { _, _ in consumePendingDeepLinkIfNeeded() }
        .onChange(of: session.authenticatedProfile?.id) { oldID, newID in
            guard oldID != newID else { return }
            allRouters.forEach { $0.reset() }
            selectedTab = .home
        }
        .task { await session.ensureFreshSession() }
        .task {
            await dependencies.push.setAuthenticated(true)
        }
        .onDisappear {
            Task { await dependencies.push.setAuthenticated(false) }
        }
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
            ReelDetailView(reelID: id, dependencies: dependencies)
        case .question(let id):
            CreatorView(
                draftID: nil,
                highlightedQuestionID: id,
                dependencies: dependencies
            )
        case .creator(let id):
            CreatorView(draftID: id, dependencies: dependencies)
        case .settings:
            MeView(session: session, dependencies: dependencies)
        }
    }

    @ViewBuilder
    private func sheetView(_ sheet: AppSheet) -> some View {
        switch sheet {
        case .ask(let recipientID, let sourceChapterID):
            QuestionComposerView(
                recipientID: recipientID,
                sourceChapterID: sourceChapterID,
                repository: dependencies.repository
            )
                .presentationDetents([.medium])
        case .editProfile:
            EditProfileView(session: session)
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

#Preview("Signed Out") {
    let dependencies = try! AppDependencies.mock()
    return ContentView(dependencies: dependencies)
        .modelContainer(dependencies.persistence.container)
}
