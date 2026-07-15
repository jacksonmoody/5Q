import FiveQDesign
import FiveQDomain
import Observation
import SwiftUI

@MainActor
@Observable
private final class FollowingProfilesModel {
    var profiles: [ProfileSummary] = []
    var isLoading = false
    var isLoadingMore = false
    var errorMessage: String?
    private(set) var hasLoaded = false

    private let repository: any ProfileRepository
    private var nextCursor: String?

    init(repository: any ProfileRepository) {
        self.repository = repository
    }

    func reload() async {
        guard !isLoading else { return }
        isLoading = true
        hasLoaded = false
        errorMessage = nil
        defer { isLoading = false }
        do {
            let page = try await repository.following(cursor: nil, limit: 25)
            profiles = page.items
            nextCursor = page.nextCursor
            hasLoaded = true
        } catch {
            errorMessage = "The people you follow are unavailable right now."
        }
    }

    func loadMoreIfNeeded(after profile: ProfileSummary) async {
        guard profile.id == profiles.last?.id,
              let cursor = nextCursor,
              !isLoadingMore
        else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await repository.following(cursor: cursor, limit: 25)
            let knownIDs = Set(profiles.map(\.id))
            profiles.append(contentsOf: page.items.filter { !knownIDs.contains($0.id) })
            nextCursor = page.nextCursor
        } catch {
            errorMessage = "More people could not be loaded."
        }
    }
}

@MainActor
struct AskView: View {
    let dependencies: AppDependencies
    let suggestions: PeopleSuggestionsModel
    @State private var search: ProfileSearchModel
    @State private var following: FollowingProfilesModel
    @State private var query = ""
    @State private var selectingProfileID: UUID?
    @State private var selectionErrorMessage: String?
    @Environment(TabRouter.self) private var router

    init(dependencies: AppDependencies, suggestions: PeopleSuggestionsModel) {
        self.dependencies = dependencies
        self.suggestions = suggestions
        _search = State(initialValue: ProfileSearchModel(repository: dependencies.repository))
        _following = State(initialValue: FollowingProfilesModel(repository: dependencies.repository))
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: FiveQSpacing.medium) {
                if normalizedQuery.isEmpty {
                    followedPeople
                    if !suggestions.hasAttemptedDiscovery {
                        PeopleSuggestionsCard(model: suggestions) { profile in
                            select(profile)
                        }
                    }
                    if following.hasLoaded && following.profiles.isEmpty {
                        searchHint
                    }
                } else {
                    searchResults
                }
            }
            .frame(maxWidth: 620)
            .padding(FiveQSpacing.medium)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Ask")
        .searchable(
            text: $query,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search by handle"
        )
        .task { await following.reload() }
        .task(id: query) { await search.search(query) }
        .onChange(of: suggestions.followedProfileIDs) { _, _ in
            Task { await following.reload() }
        }
        .refreshable { await following.reload() }
        .fiveQScreenBackground()
    }

    @ViewBuilder
    private var followedPeople: some View {
        if following.isLoading && following.profiles.isEmpty {
            HStack(spacing: FiveQSpacing.small) {
                ProgressView()
                Text("Loading people…")
                    .foregroundStyle(FiveQColor.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, FiveQSpacing.xLarge)
            .fiveQCard()
        } else if let message = following.errorMessage, following.profiles.isEmpty {
            VStack(spacing: FiveQSpacing.medium) {
                FiveQInlineNotice(
                    message: message,
                    systemImage: "wifi.exclamationmark",
                    tint: FiveQColor.secondary
                )
                Button("Try Again") {
                    Task { await following.reload() }
                }
                .frame(maxWidth: .infinity)
                .fiveQSecondaryAction()
            }
        } else {
            ForEach(following.profiles) { profile in
                Button {
                    router.sheet = .ask(recipientID: profile.id, sourceChapterID: nil)
                } label: {
                    HStack(spacing: FiveQSpacing.small) {
                        ProfileSummaryRow(profile: profile)
                        Image(systemName: "plus.bubble")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(FiveQColor.action)
                    }
                    .fiveQCard()
                }
                .buttonStyle(.plain)
                .contentShape(.rect)
                .task { await following.loadMoreIfNeeded(after: profile) }
            }

            if following.isLoadingMore {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, FiveQSpacing.medium)
            }
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        FiveQSectionHeader(
            "Search Results",
            message: "Profiles matching @\(normalizedQuery)"
        )

        if let selectionErrorMessage {
            FiveQInlineNotice(
                message: selectionErrorMessage,
                systemImage: "wifi.exclamationmark",
                tint: FiveQColor.secondary
            )
        }

        if search.isLoading {
            HStack(spacing: FiveQSpacing.small) {
                ProgressView()
                Text("Searching profiles…")
                    .foregroundStyle(FiveQColor.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, FiveQSpacing.xLarge)
            .fiveQCard()
        } else if let message = search.errorMessage {
            VStack(spacing: FiveQSpacing.medium) {
                FiveQInlineNotice(
                    message: message,
                    systemImage: "wifi.exclamationmark",
                    tint: FiveQColor.secondary
                )
                Button("Try Again") {
                    Task { await search.search(query) }
                }
                .frame(maxWidth: .infinity)
                .fiveQSecondaryAction()
            }
        } else if search.results.isEmpty {
            FiveQEmptyStateView(
                title: "No Profiles Found",
                message: "No one matches “\(normalizedQuery)” yet.",
                systemImage: "person.crop.circle.badge.questionmark"
            )
            .frame(maxWidth: .infinity)
            .fiveQCard()
        } else {
            ForEach(search.results) { profile in
                Button {
                    select(profile)
                } label: {
                    HStack(spacing: FiveQSpacing.small) {
                        ProfileSummaryRow(profile: profile)
                        if selectingProfileID == profile.id {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(FiveQColor.secondary)
                        }
                    }
                    .fiveQCard()
                }
                .buttonStyle(.plain)
                .contentShape(.rect)
                .disabled(selectingProfileID != nil)
                .task { await search.loadMoreIfNeeded(after: profile) }
            }

            if search.isLoadingMore {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, FiveQSpacing.medium)
            }
        }
    }

    private var searchHint: some View {
        HStack(spacing: FiveQSpacing.medium) {
            Image(systemName: "at")
                .font(.headline)
                .foregroundStyle(FiveQColor.action)
                .frame(width: 40, height: 40)
                .background(FiveQColor.wash, in: .circle)

            VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
                Text("Looking for someone else?")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(FiveQColor.ink)
                Text("Search by handle. You can follow them from their profile before asking.")
                    .font(.footnote)
                    .foregroundStyle(FiveQColor.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fiveQCard()
    }

    private func select(_ profile: ProfileSummary) {
        guard selectingProfileID == nil else { return }
        selectionErrorMessage = nil
        Task {
            selectingProfileID = profile.id
            defer { selectingProfileID = nil }
            do {
                let detail = try await dependencies.repository.profile(id: profile.id)
                if detail.isFollowedByViewer {
                    router.sheet = .ask(recipientID: profile.id, sourceChapterID: nil)
                } else {
                    router.navigate(to: .profile(profile.id))
                }
            } catch {
                selectionErrorMessage = "That profile is unavailable right now."
            }
        }
    }

    private var normalizedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor
struct QuestionComposerView: View {
    let recipientID: UUID
    let sourceChapterID: UUID?
    let repository: any QuestionRepository
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var isSending = false
    @State private var message: String?
    @State private var idempotencyKey = UUID()
    @FocusState private var isQuestionFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                        ZStack(alignment: .topLeading) {
                            if text.isEmpty {
                                Text("What do you want to know?")
                                    .foregroundStyle(FiveQColor.secondary)
                                    .padding(.top, FiveQSpacing.small)
                                    .padding(.leading, FiveQSpacing.xSmall)
                                    .accessibilityHidden(true)
                            }

                            TextEditor(text: $text)
                                .focused($isQuestionFocused)
                                .scrollContentBackground(.hidden)
                                .frame(minHeight: 150)
                                .foregroundStyle(FiveQColor.ink)
                                .accessibilityLabel("Question")
                        }

                        Divider()
                            .overlay(FiveQColor.divider)

                        HStack {
                            Text("Keep it short and easy to answer in one video clip.")
                                .font(.caption)
                                .foregroundStyle(FiveQColor.secondary)
                            Spacer(minLength: FiveQSpacing.small)
                            Text("\(text.count) / \(FiveQLimits.maximumQuestionLength)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(
                                    text.count > FiveQLimits.maximumQuestionLength
                                        ? Color.red
                                        : FiveQColor.secondary
                                )
                                .accessibilityLabel(
                                    "\(text.count) of \(FiveQLimits.maximumQuestionLength) characters"
                                )
                        }
                    }
                }

                if sourceChapterID != nil {
                    FiveQInlineNotice(
                        message: "This follow-up will stay connected to the original video chapter.",
                        systemImage: "arrowshape.turn.up.left"
                    )
                    .listRowBackground(Color.clear)
                }

                if let message {
                    FiveQInlineNotice(
                        message: message,
                        systemImage: "exclamationmark.triangle.fill",
                        tint: .red
                    )
                    .listRowBackground(Color.clear)
                }
            }
            .navigationTitle("Ask a Question")
            .navigationBarTitleDisplayMode(.inline)
            .fiveQScreenBackground()
            .onChange(of: text) { oldValue, newValue in
                if oldValue != newValue {
                    idempotencyKey = UUID()
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await send() }
                    } label: {
                        if isSending {
                            HStack(spacing: FiveQSpacing.xSmall) {
                                ProgressView()
                            }
                        } else {
                            Text("Send")
                                .fiveQPrimaryAction()
                        }
                    }
                    .disabled(
                        isSending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || text.count > FiveQLimits.maximumQuestionLength
                    )
                }
            }
        }
    }

    private func send() async {
        isSending = true
        defer { isSending = false }
        do {
            _ = try await repository.send(
                QuestionInput(
                    recipientID: recipientID,
                    text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                    sourceChapterID: sourceChapterID
                ),
                idempotencyKey: idempotencyKey
            )
            dismiss()
        } catch {
            message = "You must follow this person before asking them a question!"
        }
    }
}
