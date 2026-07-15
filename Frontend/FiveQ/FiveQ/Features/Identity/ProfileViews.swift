import FiveQDesign
import FiveQDomain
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

    init(repository: any ProfileRepository) { self.repository = repository }

    func search(_ query: String) async {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        currentQuery = normalizedQuery
        guard !normalizedQuery.isEmpty else {
            results = []
            nextCursor = nil
            errorMessage = nil
            isLoading = false
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            try await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let page = try await repository.search(query: normalizedQuery, cursor: nil, limit: 25)
            guard currentQuery == normalizedQuery else { return }
            results = page.items
            nextCursor = page.nextCursor
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch {
            errorMessage = "Search is unavailable right now."
        }
    }

    func loadMoreIfNeeded(after profile: ProfileSummary) async {
        guard profile.id == results.last?.id,
              let cursor = nextCursor,
              !isLoadingMore,
              !currentQuery.isEmpty
        else { return }
        let query = currentQuery
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await repository.search(query: query, cursor: cursor, limit: 25)
            guard currentQuery == query else { return }
            let knownIDs = Set(results.map(\.id))
            results.append(contentsOf: page.items.filter { !knownIDs.contains($0.id) })
            nextCursor = page.nextCursor
        } catch {
            guard currentQuery == query else { return }
            errorMessage = "More search results could not be loaded."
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
        guard let profile else { return }
        do {
            let result = try await profiles.setFollowing(
                profileID: profile.id,
                following: !profile.isFollowedByViewer
            )
            self.profile = Profile(
                id: profile.id,
                handle: profile.handle,
                displayName: profile.displayName,
                avatarURL: profile.avatarURL,
                bio: profile.bio,
                contactNameDiscoverable: profile.contactNameDiscoverable,
                isFollowedByViewer: result.following,
                followerCount: max(0, profile.followerCount + (result.following ? 1 : -1)),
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
    let dependencies: AppDependencies
    @State private var model: ProfileDetailModel
    @Environment(TabRouter.self) private var router

    init(profileID: UUID, dependencies: AppDependencies) {
        self.profileID = profileID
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
                    ProfileHeader(profile: profile)

                    if profile.isFollowedByViewer {
                        HStack(spacing: FiveQSpacing.small) {
                            Button {
                                router.sheet = .ask(recipientID: profile.id, sourceChapterID: nil)
                            } label: {
                                Text("Ask")
                                    .frame(maxWidth: .infinity)
                            }
                            .fiveQPrimaryAction()

                            Button {
                                Task { await model.toggleFollow() }
                            } label: {
                                Text("Unfollow")
                                    .frame(maxWidth: .infinity)
                            }
                            .fiveQSecondaryAction()
                        }
                    } else {
                        Button {
                            Task { await model.toggleFollow() }
                        } label: {
                            Text("Follow")
                                .frame(maxWidth: .infinity)
                        }
                        .fiveQPrimaryAction()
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

                if model.reels.isEmpty {
                    FiveQEmptyStateView(
                        title: "No Videos Yet",
                        message: "Published answers will appear here.",
                        systemImage: "play.rectangle"
                    )
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                ForEach(model.reels) { reel in
                    Button {
                        router.navigate(to: .reel(reel.id))
                    } label: {
                        ReelSummaryRow(reel: reel)
                    }
                    .buttonStyle(.plain)
                    .contentShape(.rect)
                    .listRowBackground(FiveQColor.surface)
                    .task { await model.loadMoreIfNeeded(after: reel) }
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
    }
}

@MainActor
struct MeView: View {
    let session: SessionController
    let dependencies: AppDependencies
    @Environment(TabRouter.self) private var router
    @State private var model: ProfileDetailModel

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
                    ProfileHeader(profile: profile)

                    HStack(spacing: FiveQSpacing.small) {
                        Button {
                            router.sheet = .editProfile
                        } label: {
                            Text("Edit Profile")
                                .frame(maxWidth: .infinity)
                        }
                        .fiveQPrimaryAction()
                        .accessibilityIdentifier("me.editProfile")

                        Button(role: .destructive) {
                            Task {
                                await dependencies.push.setAuthenticated(false)
                                await session.signOut()
                            }
                        } label: {
                            Text("Sign Out")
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

                ForEach(model.reels) { reel in
                    Button {
                        router.navigate(to: .reel(reel.id))
                    } label: {
                        ReelSummaryRow(reel: reel)
                    }
                    .buttonStyle(.plain)
                    .contentShape(.rect)
                    .listRowBackground(FiveQColor.surface)
                    .task { await model.loadMoreIfNeeded(after: reel) }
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
        .task(id: session.authenticatedProfile?.id) {
            guard let profileID = session.authenticatedProfile?.id else { return }
            await model.loadReels(id: profileID)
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
                    VStack(spacing: FiveQSpacing.small) {
                        Text("Edit Profile")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(FiveQColor.ink)
                    }

                    ProfileEditorCard(
                        handle: $handle,
                        displayName: $displayName,
                        bio: $bio,
                        avatarJPEGData: $avatarJPEGData,
                        avatarURL: avatarURL
                    )

                    if let error = session.errorMessage {
                        FiveQInlineNotice(
                            message: error,
                            systemImage: "exclamationmark.triangle.fill",
                            tint: FiveQColor.danger
                        )
                    }

                    Button {
                        Task {
                            await session.updateProfile(
                                profileInput,
                                avatarJPEGData: avatarJPEGData
                            )
                            if session.errorMessage == nil { dismiss() }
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
                    .disabled(!isProfileValid || session.isWorking)
                    .accessibilityIdentifier("profile.save")
                }
                .frame(maxWidth: 560)
                .padding(FiveQSpacing.large)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .fiveQScreenBackground()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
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

private struct ProfileHeader: View {
    let profile: Profile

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
                ProfileMetric(value: profile.followerCount, label: "Followers")

                Rectangle()
                    .fill(FiveQColor.divider)
                    .frame(width: 1, height: 34)

                ProfileMetric(value: profile.followingCount, label: "Following")
            }
            .padding(.top, FiveQSpacing.xSmall)
        }
    }
}

private struct ProfileMetric: View {
    let value: Int
    let label: String

    var body: some View {
        VStack(spacing: FiveQSpacing.xSmall) {
            Text(value, format: .number)
                .font(.headline.monospacedDigit())
                .foregroundStyle(FiveQColor.ink)
            Text(label)
                .font(.caption)
                .foregroundStyle(FiveQColor.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(value) \(label.lowercased())")
    }
}

struct ReelSummaryRow: View {
    let reel: Reel

    var body: some View {
        HStack(alignment: .center, spacing: FiveQSpacing.medium) {
            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                Text(reel.chapters.first?.questionText ?? "Q&A Video")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(FiveQColor.ink)
                    .lineLimit(2)
                Label(
                    "\(reel.chapters.count) chapter\(reel.chapters.count == 1 ? "" : "s")",
                    systemImage: "rectangle.stack"
                )
                .font(.caption)
                .foregroundStyle(FiveQColor.secondary)
            }

            Spacer(minLength: FiveQSpacing.small)

            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(FiveQColor.secondary)
        }
        .padding(.vertical, FiveQSpacing.xSmall)
        .contentShape(.rect)
    }
}
