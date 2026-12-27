@preconcurrency import AVFoundation
import FiveQDesign
import FiveQDomain
import FiveQMedia
import Observation
import SwiftUI

@MainActor
@Observable
final class ProfileSearchModel {
    var results: [ProfileSummary] = []
    var isLoading = false
    var isLoadingMore = false
    var errorMessage: String?

    private let repository: any ProfileRepository
    private var nextCursor: String?
    private(set) var currentQuery = ""
    private var generation = 0

    init(repository: any ProfileRepository) { self.repository = repository }

    static func handle(in query: String) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
    }

    func search(_ query: String) async {
        let normalizedQuery = Self.handle(in: query)
        generation += 1
        let request = generation
        currentQuery = normalizedQuery
        results = []
        nextCursor = nil
        errorMessage = nil
        isLoadingMore = false
        isLoading = !normalizedQuery.isEmpty && normalizedQuery.utf16.count <= 30
        guard isLoading else { return }
        defer { if generation == request { isLoading = false } }
        do {
            try await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, generation == request else { return }
            let page = try await repository.search(query: normalizedQuery, cursor: nil, limit: 25)
            guard !Task.isCancelled, generation == request else { return }
            results = page.items
            nextCursor = page.nextCursor
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == request else { return }
            errorMessage = "Search is unavailable right now."
        }
    }

    func loadMoreIfNeeded(after profile: ProfileSummary) async {
        guard profile.id == results.last?.id,
              let cursor = nextCursor,
              !isLoading, !isLoadingMore,
              !currentQuery.isEmpty
        else { return }
        let query = currentQuery
        let request = generation
        errorMessage = nil
        isLoadingMore = true
        defer { if generation == request { isLoadingMore = false } }
        do {
            let page = try await repository.search(query: query, cursor: cursor, limit: 25)
            guard !Task.isCancelled, generation == request else { return }
            let knownIDs = Set(results.map(\.id))
            results.append(contentsOf: page.items.filter { !knownIDs.contains($0.id) })
            nextCursor = page.nextCursor
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == request else { return }
            errorMessage = "More search results could not be loaded."
        }
    }
}

enum ProfileConnectionKind: Hashable, Sendable {
    case followers
    case following

    var title: String {
        switch self {
        case .followers: "Followers"
        case .following: "Following"
        }
    }

    var emptyMessage: String {
        switch self {
        case .followers: "No followers yet"
        case .following: "Not following anyone yet"
        }
    }
}

@MainActor
@Observable
private final class ProfileConnectionsModel {
    var profiles: [ProfileSummary] = []
    var isLoading = false
    var isLoadingMore = false
    var hasLoaded = false
    var errorMessage: String?

    private let repository: any ProfileRepository
    private var nextCursor: String?

    init(repository: any ProfileRepository) {
        self.repository = repository
    }

    func load(profileID: UUID, kind: ProfileConnectionKind) async {
        isLoading = true
        hasLoaded = false
        errorMessage = nil
        defer {
            isLoading = false
            hasLoaded = true
        }
        do {
            let page = try await page(
                profileID: profileID,
                kind: kind,
                cursor: nil
            )
            guard !Task.isCancelled else { return }
            profiles = page.items
            nextCursor = page.nextCursor
        } catch is CancellationError {
            return
        } catch {
            profiles = []
            nextCursor = nil
            errorMessage = "This list could not be loaded."
        }
    }

    func loadMoreIfNeeded(
        after profile: ProfileSummary,
        profileID: UUID,
        kind: ProfileConnectionKind
    ) async {
        guard profile.id == profiles.last?.id,
              let cursor = nextCursor,
              !isLoadingMore
        else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let nextPage = try await page(
                profileID: profileID,
                kind: kind,
                cursor: cursor
            )
            guard !Task.isCancelled else { return }
            let knownIDs = Set(profiles.map(\.id))
            profiles.append(contentsOf: nextPage.items.filter { !knownIDs.contains($0.id) })
            nextCursor = nextPage.nextCursor
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch {
            errorMessage = "More profiles could not be loaded."
        }
    }

    private func page(
        profileID: UUID,
        kind: ProfileConnectionKind,
        cursor: String?
    ) async throws -> CursorPage<ProfileSummary> {
        switch kind {
        case .followers:
            try await repository.followers(profileID: profileID, cursor: cursor, limit: 25)
        case .following:
            try await repository.following(profileID: profileID, cursor: cursor, limit: 25)
        }
    }
}

@MainActor
@Observable
private final class ProfileDetailModel {
    var profile: Profile?
    var reels: [Reel] = []
    var isLoading = false
    var isLoadingMore = false
    var isUpdatingFollow = false
    var message: String?
    private let profiles: any ProfileRepository
    private let reelRepository: any ReelRepository
    private var nextReelCursor: String?
    private var loadedProfileID: UUID?
    private var loadGeneration = 0

    init(profiles: any ProfileRepository, reels: any ReelRepository) {
        self.profiles = profiles
        reelRepository = reels
    }

    func load(id: UUID) async {
        loadedProfileID = id
        isLoading = true
        defer { isLoading = false }
        do {
            async let loadedProfile = profiles.profile(id: id)
            async let loadedReels = reelRepository.reels(profileID: id, cursor: nil, limit: 20)
            profile = try await loadedProfile
            let page = try await loadedReels
            guard loadedProfileID == id else { return }
            reels = page.items
            nextReelCursor = page.nextCursor
            message = nil
        } catch {
            message = "This profile could not be loaded."
        }
    }

    func loadReels(id: UUID) async {
        // A refresh started before publication can finish after the new post.
        loadGeneration += 1
        let generation = loadGeneration
        loadedProfileID = id
        isLoading = true
        defer { if generation == loadGeneration { isLoading = false } }
        do {
            let page = try await reelRepository.reels(profileID: id, cursor: nil, limit: 20)
            guard generation == loadGeneration, loadedProfileID == id else { return }
            reels = page.items
            nextReelCursor = page.nextCursor
            message = nil
        } catch {
            guard generation == loadGeneration, loadedProfileID == id else { return }
            message = "Your videos could not be loaded."
        }
    }

    func loadMoreIfNeeded(after reel: Reel) async {
        guard reel.id == reels.last?.id,
              let profileID = loadedProfileID,
              let cursor = nextReelCursor,
              !isLoadingMore
        else { return }
        let generation = loadGeneration
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await reelRepository.reels(
                profileID: profileID,
                cursor: cursor,
                limit: 20
            )
            guard generation == loadGeneration, loadedProfileID == profileID else { return }
            let knownIDs = Set(reels.map(\.id))
            reels.append(contentsOf: page.items.filter { !knownIDs.contains($0.id) })
            nextReelCursor = page.nextCursor
            message = nil
        } catch {
            guard generation == loadGeneration, loadedProfileID == profileID else { return }
            message = "Additional videos could not be loaded."
        }
    }

    func toggleFollow() async {
        guard let profile, !isUpdatingFollow else { return }
        isUpdatingFollow = true
        defer { isUpdatingFollow = false }
        do {
            let result = try await profiles.setFollowing(
                profileID: profile.id,
                following: !profile.isFollowedByViewer
            )
            guard result.profileID == profile.id, self.profile?.id == profile.id else { return }
            let change = result.following == profile.isFollowedByViewer ? 0 : (result.following ? 1 : -1)
            self.profile = Profile(
                id: profile.id,
                handle: profile.handle,
                displayName: profile.displayName,
                avatarURL: profile.avatarURL,
                bio: profile.bio,
                contactNameDiscoverable: profile.contactNameDiscoverable,
                isFollowedByViewer: result.following,
                followerCount: max(0, profile.followerCount + change),
                followingCount: profile.followingCount,
                createdAt: profile.createdAt
            )
            message = nil
        } catch {
            message = "Failed to update following. Please try again."
        }
    }
}

@MainActor
struct ProfileDetailView: View {
    let profileID: UUID
    let viewerProfileID: UUID?
    let dependencies: AppDependencies
    @State private var model: ProfileDetailModel
    @State private var selectedReel: Reel?
    @Environment(TabRouter.self) private var router

    init(
        profileID: UUID,
        viewerProfileID: UUID? = nil,
        dependencies: AppDependencies
    ) {
        self.profileID = profileID
        self.viewerProfileID = viewerProfileID
        self.dependencies = dependencies
        _model = State(initialValue: ProfileDetailModel(
            profiles: dependencies.repository,
            reels: dependencies.repository
        ))
    }

    var body: some View {
        List {
            if let profile = model.profile {
                VStack(alignment: .leading, spacing: FiveQSpacing.medium) {
                    ProfileHeader(
                        profile: profile,
                        showFollowers: { router.navigate(to: .followers(profile.id)) },
                        showFollowing: { router.navigate(to: .following(profile.id)) }
                    )

                    if profile.id != viewerProfileID && profile.isFollowedByViewer {
                        HStack(spacing: FiveQSpacing.small) {
                            Button {
                                router.sheet = .ask(recipient: profile.summary, sourceChapterID: nil)
                            } label: {
                                Text("Ask")
                                    .frame(maxWidth: .infinity)
                            }
                            .fiveQPrimaryAction()
                            .accessibilityIdentifier("profile.ask")

                            Button {
                                Task { await model.toggleFollow() }
                            } label: {
                                Text("Unfollow")
                                    .frame(maxWidth: .infinity)
                            }
                            .fiveQSecondaryAction()
                            .disabled(model.isUpdatingFollow)
                            .accessibilityIdentifier("profile.unfollow")
                        }
                    } else if profile.id != viewerProfileID {
                        Button {
                            Task { await model.toggleFollow() }
                        } label: {
                            Text("Follow")
                                .frame(maxWidth: .infinity)
                        }
                        .fiveQPrimaryAction()
                        .disabled(model.isUpdatingFollow)
                        .accessibilityIdentifier("profile.follow")
                    }
                }
                .profileSection()

                if model.isLoading && model.reels.isEmpty {
                    ProgressView("Loading videos…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, FiveQSpacing.xLarge)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } else if model.reels.isEmpty {
                    FiveQEmptyStateView(
                        title: "No Videos Yet",
                        message: "Published answers will appear here.",
                        systemImage: "play.rectangle"
                    )
                    .profileSection()
                }

                if !model.reels.isEmpty {
                    ProfileVideoGrid(
                        reels: model.reels,
                        repository: dependencies.repository,
                        playback: dependencies.playback,
                        select: { selectedReel = $0 },
                        loadMore: { await model.loadMoreIfNeeded(after: $0) }
                    )
                    .profileSection()
                }
                if model.isLoadingMore {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                if let message = model.message {
                    FiveQInlineNotice(
                        message: message,
                        systemImage: "info.circle",
                        tint: FiveQColor.secondary
                    )
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            } else if model.isLoading {
                ProgressView("Loading profile…")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, FiveQSpacing.xLarge)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else {
                FiveQEmptyStateView(
                    title: "Profile Unavailable",
                    message: model.message ?? "This profile can’t be opened right now.",
                    systemImage: "person.crop.circle.badge.exclamationmark"
                )
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .fiveQScreenBackground()
        .navigationTitle(model.profile.map { "@\($0.handle)" } ?? "Profile")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: profileID) { await model.load(id: profileID) }
        .refreshable { await model.load(id: profileID) }
        .fullScreenCover(item: $selectedReel) { reel in
            ProfileReelPlayerView(reelID: reel.id, dependencies: dependencies)
        }
    }
}

@MainActor
struct MeView: View {
    let session: SessionController
    let dependencies: AppDependencies
    @Environment(TabRouter.self) private var router
    @State private var model: ProfileDetailModel
    @State private var selectedReel: Reel?
    @State private var uploads = ProfileUploads()
    @State private var selectedUpload: PendingProfileVideo?

    init(session: SessionController, dependencies: AppDependencies) {
        self.session = session
        self.dependencies = dependencies
        _model = State(initialValue: ProfileDetailModel(
            profiles: dependencies.repository,
            reels: dependencies.repository
        ))
    }

    var body: some View {
        let pending = uploads.visible(excluding: model.reels)
        List {
            if let profile = session.authenticatedProfile {
                VStack(alignment: .leading, spacing: FiveQSpacing.medium) {
                    ProfileHeader(
                        profile: profile,
                        showFollowers: { router.navigate(to: .followers(profile.id)) },
                        showFollowing: { router.navigate(to: .following(profile.id)) }
                    )

                    Button {
                        session.clearError()
                        router.sheet = .editProfile
                    } label: {
                        Label("Edit Profile", systemImage: "pencil")
                            .frame(maxWidth: .infinity)
                    }
                    .fiveQSecondaryAction()
                    .accessibilityIdentifier("me.editProfile")
                }
                .profileSection()

                if model.isLoading && model.reels.isEmpty && pending.isEmpty {
                    ProgressView("Loading videos…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, FiveQSpacing.xLarge)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } else if model.reels.isEmpty && pending.isEmpty {
                    FiveQEmptyStateView(
                        title: "No Videos Yet",
                        message: "Published answers will appear here.",
                        systemImage: "play.rectangle"
                    )
                    .profileSection()
                }

                if !model.reels.isEmpty || !pending.isEmpty {
                    ProfileVideoGrid(
                        reels: model.reels,
                        repository: dependencies.repository,
                        playback: dependencies.playback,
                        select: { selectedReel = $0 },
                        loadMore: { await model.loadMoreIfNeeded(after: $0) },
                        pending: pending, localSources: uploads.published,
                        ownerStore: dependencies.persistence,
                        selectPending: { selectedUpload = $0 }
                    )
                    .profileSection()
                }
                if model.isLoadingMore {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                if let message = model.message {
                    FiveQInlineNotice(
                        message: message,
                        systemImage: "info.circle",
                        tint: FiveQColor.secondary
                    )
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .fiveQScreenBackground()
        .navigationTitle("My Profile")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                FiveQBrandMark(size: 22)
                    .accessibilityLabel("My Profile")
            }
        }
        .onChange(of: dependencies.persistence.publications.revision, initial: true) { _, _ in
            refreshUploads()
        }
        .onChange(of: model.reels.map(\.id)) { _, _ in refreshUploads() }
        .task(id: session.authenticatedProfile?.id) { await refresh() }
        .onChange(of: dependencies.persistence.publications.lastSuccess) { _, _ in
            if let id = session.authenticatedProfile?.id {
                Task { await model.loadReels(id: id) }
            }
        }
        .refreshable { await refresh() }
        .fullScreenCover(item: $selectedUpload) { upload in
            PendingProfilePlayer(video: upload, sound: dependencies.soundPreference)
        }
        .fullScreenCover(item: $selectedReel) { reel in
            ProfileReelPlayerView(reelID: reel.id, dependencies: dependencies)
        }
    }

    private func refreshUploads() {
        uploads.refresh(owner: session.authenticatedProfile?.id, dependencies: dependencies, reels: model.reels)
    }

    private func refresh() async {
        refreshUploads()
        guard let profileID = session.authenticatedProfile?.id else { return }
        async let counts: Void = session.refreshCurrentProfile()
        await model.loadReels(id: profileID)
        await counts
    }
}

@MainActor
struct ProfileConnectionsView: View {
    let profileID: UUID
    let kind: ProfileConnectionKind
    @State private var model: ProfileConnectionsModel
    @Environment(TabRouter.self) private var router

    init(profileID: UUID, kind: ProfileConnectionKind, dependencies: AppDependencies) {
        self.profileID = profileID
        self.kind = kind
        _model = State(initialValue: ProfileConnectionsModel(
            repository: dependencies.repository
        ))
    }

    var body: some View {
        List {
            ForEach(model.profiles) { profile in
                Button {
                    router.navigate(to: .profile(profile.id))
                } label: {
                    ProfileConnectionCard(profile: profile)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(profile.displayName), @\(profile.handle)")
                .accessibilityHint("Opens profile")
                .accessibilityIdentifier("connections.\(profile.handle)")
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
                .listRowInsets(.init(top: 6, leading: 20, bottom: 6, trailing: 20))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .task {
                    await model.loadMoreIfNeeded(
                        after: profile,
                        profileID: profileID,
                        kind: kind
                    )
                }
            }

            if model.isLoadingMore {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            if let message = model.errorMessage, !model.profiles.isEmpty {
                FiveQInlineNotice(
                    message: message,
                    systemImage: "info.circle",
                    tint: FiveQColor.secondary
                )
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .overlay {
            if model.profiles.isEmpty {
                if model.isLoading {
                    ProgressView("Loading \(kind.title.lowercased())…")
                } else if let message = model.errorMessage {
                    FiveQEmptyStateView(
                        title: message,
                        message: "Pull down to try again.",
                        systemImage: "arrow.clockwise"
                    )
                    .allowsHitTesting(false)
                } else if model.hasLoaded {
                    VStack(spacing: FiveQSpacing.medium) {
                        Image(systemName: "person.2")
                            .font(.title2.weight(.medium))
                            .foregroundStyle(FiveQColor.action)
                            .frame(width: 56, height: 56)
                            .background(FiveQColor.wash, in: .circle)
                            .accessibilityHidden(true)
                        Text(kind.emptyMessage)
                            .font(.system(.headline, design: .rounded, weight: .bold))
                            .foregroundStyle(FiveQColor.ink)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 20)
                    .allowsHitTesting(false)
                }
            }
        }
        .fiveQScreenBackground()
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: profileID) {
            await model.load(profileID: profileID, kind: kind)
        }
        .refreshable {
            await model.load(profileID: profileID, kind: kind)
        }
    }
}

private struct ProfileConnectionCard: View {
    let profile: ProfileSummary
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: FiveQSpacing.small))
            : AnyLayout(HStackLayout(spacing: 14))
        HStack(spacing: FiveQSpacing.small) {
            layout {
                FiveQAvatar(imageURL: profile.avatarURL, name: profile.displayName, size: 52)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
                    Text(profile.displayName)
                        .font(.system(.headline, design: .rounded, weight: .bold))
                        .foregroundStyle(FiveQColor.ink)
                    Text("@\(profile.handle)")
                        .font(.subheadline)
                        .foregroundStyle(FiveQColor.secondary)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "chevron.forward")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(FiveQColor.action)
                .accessibilityHidden(true)
        }
        .fiveQCard()
        .contentShape(.rect(cornerRadius: FiveQRadius.large))
    }
}

@MainActor
struct EditProfileView: View {
    let session: SessionController
    let push: PushRegistrationController
    @Environment(\.dismiss) private var dismiss
    @State private var handle: String
    @State private var displayName: String
    @State private var bio: String
    @FocusState private var focusedProfileField: ProfileEditorCard.Field?
    @State private var avatarJPEGData: Data?
    @State private var isLoadingPhoto = false
    @State private var isSigningOut = false
    private let avatarURL: URL?

    init(session: SessionController, push: PushRegistrationController) {
        self.session = session
        self.push = push
        let profile = session.authenticatedProfile
        avatarURL = profile?.avatarURL
        _handle = State(initialValue: profile?.handle ?? "")
        _displayName = State(initialValue: profile?.displayName ?? "")
        _bio = State(initialValue: profile?.bio ?? "")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: FiveQSpacing.large) {
                    ProfileEditorCard(
                        handle: $handle,
                        displayName: $displayName,
                        bio: $bio,
                        avatarJPEGData: $avatarJPEGData,
                        isLoadingPhoto: $isLoadingPhoto,
                        avatarURL: avatarURL,
                        focusedField: $focusedProfileField
                    )

                    if let error = session.errorMessage {
                        FiveQInlineNotice(
                            message: error,
                            systemImage: "exclamationmark.triangle.fill",
                            tint: FiveQColor.danger
                        )
                    }

                    Button {
                        focusedProfileField = nil
                        Task {
                            if await session.updateProfile(
                                profileInput,
                                avatarJPEGData: avatarJPEGData
                            ) { dismiss() }
                        }
                    } label: {
                        Group {
                            if session.isWorking {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(FiveQColor.onAction)
                                    .accessibilityLabel("Saving profile")
                            } else {
                                Label("Save Changes", systemImage: "checkmark")
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 24)
                    }
                    .fiveQPrimaryAction()
                    .disabled(!isProfileValid || isLoadingPhoto)
                    .accessibilityIdentifier("profile.save")

                    Button {
                        focusedProfileField = nil
                        isSigningOut = true
                        Task {
                            await push.setAuthenticated(false)
                            await session.signOut()
                        }
                    } label: {
                        Group {
                            if isSigningOut {
                                ProgressView().controlSize(.small).accessibilityLabel("Signing out")
                            } else {
                                Text("Sign Out")
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 24)
                    }
                    .fiveQSecondaryAction()
                    .accessibilityIdentifier("me.signOut")
                }
                .frame(maxWidth: 560)
                .padding(.horizontal, 20)
                .padding(.top, FiveQSpacing.medium)
                .padding(.bottom, FiveQSpacing.large)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .fiveQScreenBackground()
            .navigationTitle("Edit Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .disabled(session.isWorking || isSigningOut)
        .interactiveDismissDisabled(session.isWorking || isSigningOut)
    }

    private var isProfileValid: Bool {
        ProfileEditorValidation.isHandleValid(handle)
            && ProfileEditorValidation.isDisplayNameValid(displayName)
            && ProfileEditorValidation.isBioValid(bio)
    }

    private var profileInput: ProfileInput {
        let normalizedBio = ProfileEditorValidation.normalized(bio)
        return ProfileInput(
            handle: ProfileEditorValidation.normalized(handle),
            displayName: ProfileEditorValidation.normalized(displayName),
            avatarURL: avatarURL,
            bio: normalizedBio.isEmpty ? nil : normalizedBio
        )
    }
}

struct ProfileSummaryRow: View {
    let profile: ProfileSummary

    var body: some View {
        HStack(spacing: FiveQSpacing.medium) {
            FiveQAvatar(
                imageURL: profile.avatarURL,
                name: profile.displayName,
                size: 46
            )
            VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
                Text(profile.displayName)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(FiveQColor.ink)
                Text("@\(profile.handle)")
                    .font(.subheadline)
                    .foregroundStyle(FiveQColor.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, FiveQSpacing.xSmall)
        .contentShape(.rect)
    }
}

private extension View {
    func profileSection() -> some View {
        frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
            .listRowInsets(.init(top: 14, leading: 20, bottom: 12, trailing: 20))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

private struct ProfileHeader: View {
    let profile: Profile
    let showFollowers: () -> Void
    let showFollowing: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let identity = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                : AnyLayout(HStackLayout(spacing: FiveQSpacing.medium))
            identity {
                FiveQAvatar(imageURL: profile.avatarURL, name: profile.displayName, size: 76)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
                    Text(profile.displayName)
                        .font(.system(.title2, design: .rounded, weight: .bold))
                        .foregroundStyle(FiveQColor.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text("@\(profile.handle)")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(FiveQColor.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            if let bio = profile.bio, !bio.isEmpty {
                Text(bio)
                    .font(.body)
                    .foregroundStyle(FiveQColor.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, FiveQSpacing.xSmall)
            }

            HStack(spacing: FiveQSpacing.small) {
                ProfileMetric(value: profile.followerCount, label: "Followers", action: showFollowers)
                Rectangle()
                    .fill(FiveQColor.divider)
                    .frame(width: 1, height: 24)
                ProfileMetric(value: profile.followingCount, label: "Following", action: showFollowing)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ProfileMetric: View {
    let value: Int
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { metric }
                VStack(spacing: 2) { metric }
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .contentShape(.rect)
        .accessibilityIdentifier("profile.metric.\(label.lowercased())")
        .accessibilityLabel("\(value) \(metricLabel.lowercased())")
        .accessibilityHint("Shows \(label.lowercased())")
    }

    @ViewBuilder private var metric: some View {
        Text(value, format: .number)
            .font(.system(.headline, design: .rounded, weight: .bold).monospacedDigit())
            .foregroundStyle(FiveQColor.ink)
        Text(metricLabel)
            .font(.subheadline)
            .foregroundStyle(FiveQColor.secondary)
    }

    private var metricLabel: String {
        value == 1 && label == "Followers" ? "Follower" : label
    }
}

@MainActor
private struct ProfileVideoGrid: View {
    let reels: [Reel]
    let repository: any ReelRepository
    let playback: PlaybackCoordinator
    let select: (Reel) -> Void
    let loadMore: (Reel) async -> Void

    var pending: [PendingProfileVideo] = []
    var localSources: [UUID: PublishJobRecord] = [:]
    var ownerStore: LocalPersistenceController?
    var selectPending: ((PendingProfileVideo) -> Void)?

    @State private var thumbnails: [UUID: CGImage] = [:]
    @State private var loadingReelIDs: Set<UUID> = []
    @State private var failedReelIDs: Set<UUID> = []

    var body: some View {
        // Give a single video the full width. Larger libraries keep a
        // consistent portrait grid, including a partially filled last row.
        let single = reels.count + pending.count == 1
        let columns = [GridItem(single ? .flexible() : .adaptive(minimum: 145), spacing: 10)]
        VStack(alignment: .leading, spacing: 12) {
            Text("Videos")
                .font(.system(.title3, design: .rounded, weight: .bold))
                .foregroundStyle(FiveQColor.ink)
                .accessibilityAddTraits(.isHeader)

            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(pending) { upload in
                    Button { selectPending?(upload) } label: {
                        ProfileVideoGridCell(
                            question: upload.recipe.chapters.first?.questionText,
                            views: nil, thumbnail: thumbnails[upload.id],
                            failedToLoad: failedReelIDs.contains(upload.id),
                            isSingle: single, publisher: upload.publisher
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(upload.recipe.chapters.first?.questionText ?? "Q&A Video")
                    .accessibilityValue(upload.job.isInProgress ? "Publishing, only you can preview" : "Published")
                    .accessibilityHint("Plays a local preview")
                    .accessibilityIdentifier("me.pendingVideo")
                    .task(id: upload.id) {
                        guard let ownerStore else { return }
                        let cover = await ownerStore.publications.covers.image(for: upload.job, in: ownerStore)
                        guard !Task.isCancelled else { return }
                        thumbnails[upload.id] = cover
                        if cover == nil { failedReelIDs.insert(upload.id) }
                    }
                }
                ForEach(reels) { reel in
                    Button {
                        select(reel)
                    } label: {
                        ProfileVideoGridCell(
                            question: reel.chapters.first?.questionText,
                            views: reel.uniqueViewCount,
                            thumbnail: thumbnails[reel.id] ?? localSources[reel.id].flatMap { thumbnails[$0.id] },
                            failedToLoad: failedReelIDs.contains(reel.id),
                            isSingle: single
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(reel.chapters.first?.questionText ?? "Q&A Video")
                    .accessibilityValue(
                        "\(reel.uniqueViewCount) view\(reel.uniqueViewCount == 1 ? "" : "s")"
                    )
                    .accessibilityHint("Plays the video full screen")
                    .accessibilityIdentifier(ownerStore == nil ? "profile.video" : "me.video")
                    .task(id: reel.id) {
                        await loadThumbnail(for: reel)
                    }
                    .task {
                        await loadMore(reel)
                    }
                }
            }
        }
    }

    private func loadThumbnail(for reel: Reel) async {
        guard thumbnails[reel.id] == nil,
              !failedReelIDs.contains(reel.id),
              loadingReelIDs.insert(reel.id).inserted
        else { return }
        defer { loadingReelIDs.remove(reel.id) }

        if let ownerStore, let job = localSources[reel.id],
           let image = await ownerStore.publications.covers.image(for: job, in: ownerStore) {
            thumbnails[reel.id] = image
            return
        }
        guard !Task.isCancelled else { return }
        do {
            let session = try await repository.playbackSession(reelID: reel.id)
            let asset = try playback.asset(for: session)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = reels.count == 1
                ? CGSize(width: 1_080, height: 1_920)
                : CGSize(width: 540, height: 960)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let coverTime = CMTime(
                value: Int64(reel.media.coverFrameMilliseconds),
                timescale: 1_000
            )
            let image = try await generator.image(at: coverTime).image
            guard !Task.isCancelled else { return }
            thumbnails[reel.id] = image
        } catch is CancellationError {
            return
        } catch {
            failedReelIDs.insert(reel.id)
        }
    }
}

private struct ProfileVideoGridCell: View {
    let question: String?
    let views: Int?
    let thumbnail: CGImage?
    let failedToLoad: Bool
    let isSingle: Bool
    var publisher: PublishCoordinator?

    var body: some View {
        // Let the poster define the layout so a portrait cover cannot
        // resize the row when the image finishes loading.
        Color.black
            .aspectRatio(isSingle ? 5.0 / 4.0 : 3.0 / 4.0, contentMode: .fit)
            .overlay {
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1)
                        .resizable()
                        .scaledToFill()
                } else if failedToLoad {
                    Image(systemName: "film")
                        .font(.title)
                        .foregroundStyle(.white.opacity(0.75))
                } else {
                    ProgressView().tint(.white)
                }
            }
            .overlay {
                LinearGradient(
                    colors: [.clear, .black.opacity(0.1), .black.opacity(0.84)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                    if let question {
                        Text(question)
                            .font(.system(isSingle ? .title2 : .subheadline, design: .rounded, weight: .bold))
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                    }
                    if let views {
                        HStack(spacing: 6) {
                            Image(systemName: "play.fill")
                            Text(views, format: .number.notation(.compactName))
                        }
                        .font(.caption.weight(.semibold))
                    } else if let publisher, publisher.stage != .succeeded {
                        ProgressView(value: publisher.progressFraction)
                            .tint(Color(red: 0.54, green: 0.83, blue: 1))
                            .background(.white.opacity(0.25), in: .capsule)
                    }
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                .padding(isSingle ? 20 : 12)
            }
            .overlay(alignment: .topLeading) {
                if let publisher, publisher.stage != .succeeded {
                    PrivatePublicationLabel()
                        .padding(isSingle ? 14 : 9)
                }
            }
            .clipShape(.rect(cornerRadius: isSingle ? FiveQRadius.large : FiveQRadius.medium))
            .contentShape(.rect)
    }
}
