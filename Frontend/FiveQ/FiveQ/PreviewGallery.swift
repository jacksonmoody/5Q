import Foundation
import FiveQDesign
import FiveQDomain
import SwiftData
import SwiftUI

@MainActor
private struct FiveQPreviewHost<Content: View>: View {
    private let dependencies: AppDependencies
    private let content: Content
    @State private var router = TabRouter()

    init(@ViewBuilder content: (AppDependencies) -> Content) {
        let dependencies = try! AppDependencies.mock()
        self.dependencies = dependencies
        self.content = content(dependencies)
    }

    var body: some View {
        ZStack {
            FiveQColor.canvas.ignoresSafeArea()
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FiveQColor.canvas.ignoresSafeArea())
        .environment(router)
        .modelContainer(dependencies.persistence.container)
    }
}

private let previewFriendID = UUID(
    uuidString: "64D1FA3B-701A-4A92-B8A4-3BCB73A4B157"
)!

private let previewQuestionID = UUID(
    uuidString: "6AD606D3-F175-4CE1-84DC-C3AD8F0348C1"
)!

private let previewReelID = UUID(
    uuidString: "9CB3DF4B-10AA-4711-97A8-A94F064AE95A"
)!

private let previewEngagementReel = Reel(
    id: previewReelID,
    author: ProfileSummary(
        id: UUID(uuidString: "28AF2E44-2AFD-4D42-8B76-31A72186953B")!,
        handle: "fiveq_member",
        displayName: "FiveQ Member"
    ),
    chapters: [],
    media: ReelMedia(
        url: URL(string: "https://media.example.com/reels/preview.mp4")!,
        durationMilliseconds: 15_000,
        coverFrameMilliseconds: 4_000
    ),
    likeCount: 128,
    commentCount: 18,
    uniqueViewCount: 2_451,
    shareCount: 27,
    viewerHasLiked: true,
    publishedAt: .now
)

@MainActor
private struct AuthenticatedMePreview: View {
    let dependencies: AppDependencies
    @State private var session: SessionController

    init(dependencies: AppDependencies) {
        self.dependencies = dependencies
        _session = State(initialValue: SessionController(dependencies: dependencies))
    }

    var body: some View {
        NavigationStack {
            MeView(session: session, dependencies: dependencies)
        }
        .task {
            if session.authenticatedProfile == nil {
                await session.signIn(email: "preview@fiveq.app", password: "PreviewPass1!")
            }
        }
    }
}

@MainActor
private struct AuthenticatedEditProfilePreview: View {
    let dependencies: AppDependencies
    @State private var session: SessionController

    init(dependencies: AppDependencies) {
        self.dependencies = dependencies
        _session = State(initialValue: SessionController(dependencies: dependencies))
    }

    var body: some View {
        Group {
            if session.authenticatedProfile == nil {
                FiveQLoadingView(message: "Loading profile…")
            } else {
                EditProfileView(session: session, push: dependencies.push)
            }
        }
        .task {
            if session.authenticatedProfile == nil {
                await session.signIn(email: "preview@fiveq.app", password: "PreviewPass1!")
            }
        }
    }
}

#Preview("01 · Welcome") {
    WelcomeView {}
}

#Preview("01 · Welcome · Dark") {
    WelcomeView {}
        .preferredColorScheme(.dark)
}

#Preview("02 · Auth · Sign In") {
    FiveQPreviewHost { dependencies in
        AuthFlowView(
            session: SessionController(dependencies: dependencies),
            initialMode: .signIn
        )
    }
}

#Preview("03 · Auth · Verified Email") {
    FiveQPreviewHost { dependencies in
        NavigationStack {
            AuthFlowView(
                session: SessionController(dependencies: dependencies),
                callout: .emailVerified
            )
        }
    }
}

#Preview("04 · Auth · Register") {
    FiveQPreviewHost { dependencies in
        AuthFlowView(
            session: SessionController(dependencies: dependencies),
            initialMode: .register
        )
    }
}

#if DEBUG
#Preview("05 · Onboarding · Profile") {
    FiveQPreviewHost { dependencies in
        OnboardingView.profilePreview(dependencies: dependencies)
    }
}

#Preview("06 · Onboarding · People") {
    FiveQPreviewHost { dependencies in
        OnboardingView.peoplePreview(dependencies: dependencies)
    }
}

#Preview("07 · Onboarding · Notifications") {
    FiveQPreviewHost { dependencies in
        OnboardingView.notificationsPreview(dependencies: dependencies)
    }
}
#endif

#Preview("08 · Ask · People") {
    FiveQPreviewHost { dependencies in
        NavigationStack {
            AskView(
                dependencies: dependencies,
                suggestions: PeopleSuggestionsModel(repository: dependencies.repository)
            )
        }
    }
}

#Preview("09 · Account · Me") {
    FiveQPreviewHost { dependencies in
        AuthenticatedMePreview(dependencies: dependencies)
    }
}

#Preview("10 · Account · Edit Profile") {
    FiveQPreviewHost { dependencies in
        AuthenticatedEditProfilePreview(dependencies: dependencies)
    }
}

#Preview("11 · Answer · Questions") {
    FiveQPreviewHost { dependencies in
        NavigationStack {
            CreatorView(draftID: nil, dependencies: dependencies)
        }
    }
}

#Preview("12 · Answer · Highlighted Question") {
    FiveQPreviewHost { dependencies in
        NavigationStack {
            CreatorView(
                draftID: nil,
                highlightedQuestionID: previewQuestionID,
                dependencies: dependencies
            )
        }
    }
}

#Preview("13 · Profile · Seeded Friend") {
    FiveQPreviewHost { dependencies in
        NavigationStack {
            ProfileDetailView(
                profileID: previewFriendID,
                dependencies: dependencies
            )
        }
    }
}

#Preview("14 · Feed · Engagement Controls") {
    ZStack(alignment: .trailing) {
        Color.black.ignoresSafeArea()
        FeedEngagementRail(
            reel: previewEngagementReel,
            isLikePending: false,
            isMuted: true,
            toggleLike: {},
            openComments: {},
            share: {},
            toggleSound: {}
        )
        .padding(FiveQSpacing.large)
    }
}

#Preview("15 · Feed · Comments") {
    FiveQPreviewHost { dependencies in
        CommentsSheet(model: CommentsModel(
            reelID: previewReelID,
            repository: dependencies.repository
        ))
    }
}
