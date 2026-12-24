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
    private var currentQuery = ""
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
        case .followers: "No one follows this profile yet."
        case .following: "This profile isn’t following anyone yet."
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
        loadedProfileID = id
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await reelRepository.reels(profileID: id, cursor: nil, limit: 20)
            guard loadedProfileID == id else { return }
            reels = page.items
            nextReelCursor = page.nextCursor
            message = nil
        } catch {
            guard loadedProfileID == id else { return }
            message = "Your videos could not be loaded."
        }
    }

    func loadMoreIfNeeded(after reel: Reel) async {
        guard reel.id == reels.last?.id,
              let profileID = loadedProfileID,
              let cursor = nextReelCursor,
              !isLoadingMore
        else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await reelRepository.reels(
                profileID: profileID,
                cursor: cursor,
                limit: 20
            )
            guard loadedProfileID == profileID else { return }
            let knownIDs = Set(reels.map(\.id))
            reels.append(contentsOf: page.items.filter { !knownIDs.contains($0.id) })
            nextReelCursor = page.nextCursor
            message = nil
        } catch {
            guard loadedProfileID == profileID else { return }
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
                                router.sheet = .ask(recipientID: profile.id, sourceChapterID: nil)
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
                .fiveQCard()
                .listRowInsets(.init(
                    top: FiveQSpacing.medium,
                    leading: FiveQSpacing.medium,
                    bottom: FiveQSpacing.medium,
                    trailing: FiveQSpacing.medium
                ))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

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
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }

                if !model.reels.isEmpty {
                    ProfileVideoGrid(
                        reels: model.reels,
                        repository: dependencies.repository,
                        playback: dependencies.playback,
                        select: { selectedReel = $0 },
                        loadMore: { await model.loadMoreIfNeeded(after: $0) }
                    )
                    .listRowInsets(.init())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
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
    @State private var isSigningOut = false

    init(session: SessionController, dependencies: AppDependencies) {
        self.session = session
        self.dependencies = dependencies
        _model = State(initialValue: ProfileDetailModel(
            profiles: dependencies.repository,
            reels: dependencies.repository
        ))
    }

    var body: some View {
        List {
            if let profile = session.authenticatedProfile {
                VStack(alignment: .leading, spacing: FiveQSpacing.medium) {
                    ProfileHeader(
                        profile: profile,
                        showFollowers: { router.navigate(to: .followers(profile.id)) },
                        showFollowing: { router.navigate(to: .following(profile.id)) }
                    )

                    HStack(spacing: FiveQSpacing.small) {
                        Button {
                            session.clearError()
                            router.sheet = .editProfile
                        } label: {
                            Text("Edit Profile")
                                .frame(maxWidth: .infinity)
                        }
                        .fiveQPrimaryAction()
                        .accessibilityIdentifier("me.editProfile")

                        Button(role: .destructive) {
                            isSigningOut = true
                            Task {
                                await dependencies.push.setAuthenticated(false)
                                await session.signOut()
                            }
                        } label: {
                            Group {
                                if isSigningOut {
                                    ProgressView().accessibilityLabel("Signing out")
                                } else {
                                    Text("Sign Out")
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .fiveQDestructiveAction()
                        .accessibilityIdentifier("me.signOut")
                    }
                }
                .fiveQCard()
                .listRowInsets(.init(
                    top: FiveQSpacing.medium,
                    leading: FiveQSpacing.medium,
                    bottom: FiveQSpacing.medium,
                    trailing: FiveQSpacing.medium
                ))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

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
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }

                if !model.reels.isEmpty {
                    ProfileVideoGrid(
                        reels: model.reels,
                        repository: dependencies.repository,
                        playback: dependencies.playback,
                        select: { selectedReel = $0 },
                        loadMore: { await model.loadMoreIfNeeded(after: $0) }
                    )
                    .listRowInsets(.init())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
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
        .disabled(isSigningOut)
        .task(id: session.authenticatedProfile?.id) { await refresh() }
        .refreshable { await refresh() }
        .fullScreenCover(item: $selectedReel) { reel in
            ProfileReelPlayerView(reelID: reel.id, dependencies: dependencies)
        }
    }

    private func refresh() async {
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
            if model.isLoading && model.profiles.isEmpty {
                ProgressView("Loading \(kind.title.lowercased())…")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, FiveQSpacing.xLarge)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else if model.hasLoaded && model.profiles.isEmpty {
                FiveQEmptyStateView(
                    title: "No \(kind.title) Yet",
                    message: model.errorMessage ?? kind.emptyMessage,
                    systemImage: "person.2"
                )
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            ForEach(model.profiles) { profile in
                Button {
                    router.navigate(to: .profile(profile.id))
                } label: {
                    ProfileSummaryRow(profile: profile)
                }
                .buttonStyle(.plain)
                .contentShape(.rect)
                .accessibilityIdentifier("connections.\(profile.handle)")
                .listRowBackground(FiveQColor.surface)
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
        .fiveQScreenBackground()
        .navigationTitle(kind.title)
        .task(id: profileID) {
            await model.load(profileID: profileID, kind: kind)
        }
        .refreshable {
            await model.load(profileID: profileID, kind: kind)
        }
    }
}

@MainActor
struct EditProfileView: View {
    let session: SessionController
    @Environment(\.dismiss) private var dismiss
    @State private var handle: String
    @State private var displayName: String
    @State private var bio: String
    @State private var avatarJPEGData: Data?
    @State private var isLoadingPhoto = false
    @State private var removePhoto = false
    private let avatarURL: URL?

    init(session: SessionController) {
        self.session = session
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
                        avatarURL: removePhoto ? nil : avatarURL,
                        onRemovePhoto: { removePhoto = true }
                    )
                    .disabled(session.isWorking)

                    if let error = session.errorMessage {
                        FiveQInlineNotice(
                            message: error,
                            systemImage: "exclamationmark.triangle.fill",
                            tint: FiveQColor.danger
                        )
                    }

                    Button {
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
                            } else {
                                Label("Save Changes", systemImage: "checkmark")
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .fiveQPrimaryAction()
                    .disabled(!isProfileValid || session.isWorking || isLoadingPhoto)
                    .accessibilityIdentifier("profile.save")
                }
                .frame(maxWidth: 560)
                .padding(FiveQSpacing.large)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .fiveQScreenBackground()
            .navigationTitle("Edit Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(session.isWorking)
                }
            }
        }
        .interactiveDismissDisabled(session.isWorking)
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
            avatarURL: removePhoto ? nil : avatarURL,
            removeAvatar: removePhoto && avatarURL != nil && avatarJPEGData == nil,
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

private struct ProfileHeader: View {
    let profile: Profile
    let showFollowers: () -> Void
    let showFollowing: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: FiveQSpacing.medium) {
            HStack(alignment: .center, spacing: FiveQSpacing.medium) {
                FiveQAvatar(
                    imageURL: profile.avatarURL,
                    name: profile.displayName,
                    size: 82
                )

                VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
                    Text(profile.displayName)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(FiveQColor.ink)
                    Text("@\(profile.handle)")
                        .font(.subheadline)
                        .foregroundStyle(FiveQColor.secondary)
                }
            }

            if let bio = profile.bio, !bio.isEmpty {
                Text(bio)
                    .font(.body)
                    .foregroundStyle(FiveQColor.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 0) {
                ProfileMetric(
                    value: profile.followerCount,
                    label: "Followers",
                    action: showFollowers
                )

                Rectangle()
                    .fill(FiveQColor.divider)
                    .frame(width: 1, height: 34)

                ProfileMetric(
                    value: profile.followingCount,
                    label: "Following",
                    action: showFollowing
                )
            }
            .padding(.top, FiveQSpacing.xSmall)
        }
    }
}

private struct ProfileMetric: View {
    let value: Int
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: FiveQSpacing.xSmall) {
                Text(value, format: .number)
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(FiveQColor.ink)
                Text(metricLabel)
                    .font(.caption)
                    .foregroundStyle(FiveQColor.secondary)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .contentShape(.rect)
        .accessibilityIdentifier("profile.metric.\(label.lowercased())")
        .accessibilityLabel("\(value) \(metricLabel.lowercased())")
        .accessibilityHint("Shows \(label.lowercased())")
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

    @State private var thumbnails: [UUID: CGImage] = [:]
    @State private var loadingReelIDs: Set<UUID> = []
    @State private var failedReelIDs: Set<UUID> = []

    private let columns = Array(
        repeating: GridItem(.flexible(minimum: 0), spacing: 1),
        count: 3
    )

    var body: some View {
        LazyVGrid(columns: columns, spacing: 1) {
            ForEach(Array(reels.enumerated()), id: \.element.id) { index, reel in
                Button {
                    select(reel)
                } label: {
                    ProfileVideoGridCell(
                        reel: reel,
                        thumbnail: thumbnails[reel.id],
                        failedToLoad: failedReelIDs.contains(reel.id),
                        cornerRadii: cornerRadii(for: index)
                    )
                }
                .buttonStyle(.plain)
                .contentShape(.rect)
                .accessibilityLabel(reel.chapters.first?.questionText ?? "Q&A Video")
                .accessibilityValue(
                    "\(reel.uniqueViewCount) view\(reel.uniqueViewCount == 1 ? "" : "s")"
                )
                .accessibilityHint("Plays the video full screen")
                .task(id: reel.id) {
                    await loadThumbnail(for: reel)
                }
                .task {
                    await loadMore(reel)
                }
            }
        }
        .padding(.horizontal, FiveQSpacing.small)
    }

    private func cornerRadii(for index: Int) -> RectangleCornerRadii {
        let columnCount = 3
        let column = index % columnCount
        let lastRowStart = ((reels.count - 1) / columnCount) * columnCount
        let lastColumn = (reels.count - 1) % columnCount
        let firstRowLastColumn = min(reels.count, columnCount) - 1
        let isFirstRow = index < columnCount
        let isLastRow = index >= lastRowStart
        let radius = FiveQRadius.medium

        return RectangleCornerRadii(
            topLeading: isFirstRow && column == 0 ? radius : 0,
            bottomLeading: isLastRow && column == 0 ? radius : 0,
            bottomTrailing: isLastRow && column == lastColumn ? radius : 0,
            topTrailing: isFirstRow && column == firstRowLastColumn ? radius : 0
        )
    }

    private func loadThumbnail(for reel: Reel) async {
        guard thumbnails[reel.id] == nil,
              !failedReelIDs.contains(reel.id),
              loadingReelIDs.insert(reel.id).inserted
        else { return }
        defer { loadingReelIDs.remove(reel.id) }

        do {
            let session = try await repository.playbackSession(reelID: reel.id)
            let asset = try playback.asset(for: session)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 480, height: 640)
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
    let reel: Reel
    let thumbnail: CGImage?
    let failedToLoad: Bool
    let cornerRadii: RectangleCornerRadii

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black

            if let thumbnail {
                Image(decorative: thumbnail, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else if failedToLoad {
                Image(systemName: "film")
                    .font(.title)
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
            } else {
                ProgressView()
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            LinearGradient(
                colors: [.clear, .black.opacity(0.62)],
                startPoint: .center,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            HStack(spacing: 10) {
                Image(systemName: "play.fill")
                Text(reel.uniqueViewCount, format: .number.notation(.compactName))
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.65), radius: 2, y: 1)
            .padding(12)
        }
        .aspectRatio(3 / 4, contentMode: .fit)
        .clipShape(UnevenRoundedRectangle(cornerRadii: cornerRadii, style: .continuous))
    }
}
