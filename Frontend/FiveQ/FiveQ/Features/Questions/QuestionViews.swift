import FiveQData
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
    private var generation = 0

    init(repository: any ProfileRepository) {
        self.repository = repository
    }

    func reload() async {
        generation += 1
        let request = generation
        isLoadingMore = false
        isLoading = true
        errorMessage = nil
        defer { if generation == request { isLoading = false } }
        do {
            let page = try await repository.following(cursor: nil, limit: 25)
            guard !Task.isCancelled, generation == request else { return }
            profiles = page.items
            nextCursor = page.nextCursor
            hasLoaded = true
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == request else { return }
            errorMessage = "The people you follow are unavailable right now."
        }
    }

    func loadMoreIfNeeded(after profile: ProfileSummary) async {
        guard profile.id == profiles.last?.id,
              let cursor = nextCursor,
              !isLoading, !isLoadingMore
        else { return }
        let request = generation
        errorMessage = nil
        isLoadingMore = true
        defer { if generation == request { isLoadingMore = false } }
        do {
            let page = try await repository.following(cursor: cursor, limit: 25)
            guard !Task.isCancelled, generation == request else { return }
            let knownIDs = Set(profiles.map(\.id))
            profiles.append(contentsOf: page.items.filter { !knownIDs.contains($0.id) })
            nextCursor = page.nextCursor
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == request else { return }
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
    @State private var showSuggestions: Bool
    @State private var selectingProfileID: UUID?
    @State private var selectionErrorMessage: String?
    @Environment(TabRouter.self) private var router

    init(dependencies: AppDependencies, suggestions: PeopleSuggestionsModel) {
        self.dependencies = dependencies
        self.suggestions = suggestions
        // Keep this attempt's results visible until the user leaves Ask.
        _showSuggestions = State(initialValue: !suggestions.hasAttemptedDiscovery)
        _search = State(initialValue: ProfileSearchModel(repository: dependencies.repository))
        _following = State(initialValue: FollowingProfilesModel(repository: dependencies.repository))
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: FiveQSpacing.medium) {
                if let selectionErrorMessage {
                    FiveQInlineNotice(
                        message: selectionErrorMessage,
                        systemImage: "wifi.exclamationmark",
                        tint: FiveQColor.secondary
                    )
                }
                if normalizedQuery.isEmpty {
                    followedPeople
                    if showSuggestions {
                        PeopleSuggestionsCard(model: suggestions) { profile in
                            if selectingProfileID == nil { selectingProfileID = profile.id }
                        }
                    }
                    if following.hasLoaded && following.profiles.isEmpty && following.errorMessage == nil {
                        searchHint
                    }
                } else {
                    searchResults
                }
            }
            // The same profile can be in both lists, with different actions.
            // Start a fresh stack when switching between following and search.
            .id(normalizedQuery.isEmpty)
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
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .scrollDismissesKeyboard(.interactively)
        .task { await following.reload() }
        .task(id: normalizedQuery) { await search.search(query) }
        .task(id: selectingProfileID) {
            if let selectingProfileID { await select(selectingProfileID) }
        }
        .onChange(of: normalizedQuery) {
            selectingProfileID = nil
            selectionErrorMessage = nil
        }
        .onDisappear {
            selectingProfileID = nil
            showSuggestions = !suggestions.hasAttemptedDiscovery
        }
        .onChange(of: suggestions.followedProfileIDs) { _, _ in
            Task { await following.reload() }
        }
        .refreshable {
            if normalizedQuery.isEmpty {
                await following.reload()
            } else {
                await search.search(query)
            }
        }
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
            retryRow(message: message) { await following.reload() }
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
                .disabled(selectingProfileID != nil)
                .accessibilityHint("Ask @\(profile.handle) a question")
                .accessibilityIdentifier("ask.following.\(profile.handle)")
                .task(id: following.isLoading) { await following.loadMoreIfNeeded(after: profile) }
            }

            if following.isLoadingMore {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, FiveQSpacing.medium)
            } else if let message = following.errorMessage {
                retryRow(message: message) { await following.reload() }
            }
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        FiveQSectionHeader(
            "Search Results",
            message: "Profiles matching @\(normalizedQuery)"
        )

        if search.isLoading {
            HStack(spacing: FiveQSpacing.small) {
                ProgressView()
                Text("Searching profiles…")
                    .foregroundStyle(FiveQColor.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, FiveQSpacing.xLarge)
            .fiveQCard()
        } else if let message = search.errorMessage, search.results.isEmpty {
            retryRow(message: message) { await search.search(query) }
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
                    selectingProfileID = profile.id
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
                .accessibilityIdentifier("ask.result.\(profile.handle)")
                .task { await search.loadMoreIfNeeded(after: profile) }
            }

            if search.isLoadingMore {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, FiveQSpacing.medium)
            } else if let message = search.errorMessage, let last = search.results.last {
                retryRow(message: message) { await search.loadMoreIfNeeded(after: last) }
            }
        }
    }

    private func retryRow(message: String, retry: @escaping @MainActor () async -> Void) -> some View {
        VStack(spacing: FiveQSpacing.medium) {
            FiveQInlineNotice(
                message: message,
                systemImage: "wifi.exclamationmark",
                tint: FiveQColor.secondary
            )
            Button("Try Again") { Task { await retry() } }
                .frame(maxWidth: .infinity)
                .fiveQSecondaryAction()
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
                Text("Search by handle, then follow them to begin asking questions.")
                    .font(.footnote)
                    .foregroundStyle(FiveQColor.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fiveQCard()
    }

    private func select(_ profileID: UUID) async {
        selectionErrorMessage = nil
        defer {
            if selectingProfileID == profileID { selectingProfileID = nil }
        }
        do {
            let detail = try await dependencies.repository.profile(id: profileID)
            guard !Task.isCancelled, selectingProfileID == profileID else { return }
            if detail.isFollowedByViewer {
                router.sheet = .ask(recipientID: profileID, sourceChapterID: nil)
            } else {
                router.navigate(to: .profile(profileID))
            }
        } catch {
            guard !Task.isCancelled, selectingProfileID == profileID else { return }
            selectionErrorMessage = "That profile is unavailable right now."
        }
    }

    private var normalizedQuery: String {
        ProfileSearchModel.handle(in: query)
    }
}

@MainActor
@Observable
final class QuestionComposerModel {
    let recipientID: UUID
    let sourceChapterID: UUID?
    private let repository: any QuestionRepository
    var text = "" {
        didSet { message = nil }
    }
    private(set) var isSending = false
    private(set) var message: String?
    private var pendingText: String?
    private var idempotencyKey = UUID()

    init(recipientID: UUID, sourceChapterID: UUID?, repository: any QuestionRepository) {
        self.recipientID = recipientID
        self.sourceChapterID = sourceChapterID
        self.repository = repository
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var length: Int { trimmed.unicodeScalars.count }
    var canSend: Bool { !isSending && (1 ... FiveQLimits.maximumQuestionLength).contains(length) }

    func send() async -> Bool {
        guard canSend else { return false }
        isSending = true
        message = nil
        defer { isSending = false }
        let input = QuestionInput(
            recipientID: recipientID,
            text: trimmed,
            sourceChapterID: sourceChapterID
        )
        if pendingText != input.text {
            pendingText = input.text
            idempotencyKey = UUID()
        }
        let key = idempotencyKey
        do {
            _ = try await EngagementRetry.once {
                try await self.repository.send(input, idempotencyKey: key)
            }
            pendingText = nil
            return true
        } catch is CancellationError {
            return false
        } catch {
            message = Self.failureMessage(for: error)
            return false
        }
    }

    private static func failureMessage(for error: Error) -> String {
        switch error {
        case APITransportError.authenticationRequired, APITransportError.api(401, _):
            return "Sign in again to send this question."
        case let APITransportError.api(_, detail) where detail.code == "recipient_not_followed":
            return "Follow this person before asking a question."
        case let APITransportError.api(_, detail) where detail.code == "invalid_source_chapter":
            return "This chapter is no longer available for follow-up questions."
        case APITransportError.api(429, _):
            return "Please wait a moment before sending another question."
        default:
            return "We couldn’t confirm your question was sent. Please try again."
        }
    }
}

private struct QuestionExamples: View {
    let isFollowUp: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var index = 0

    private static let questions = [
        "What made you laugh today?",
        "What’s your hidden talent?",
        "Where do you go to unwind?",
        "Who taught you the most?",
        "What’s your go-to karaoke song?",
        "What would you try if you had a free week?",
        "What meal feels like home?",
        "What’s the best advice you ignored?"
    ]

    private static let followUps = [
        "What happened next?",
        "How did that feel?",
        "What surprised you most?",
        "Would you do anything differently?",
        "Who did you tell first?",
        "What do you remember most?",
        "What was the hardest part?",
        "How do you feel about it now?"
    ]

    var body: some View {
        let examples = isFollowUp ? Self.followUps : Self.questions
        ZStack(alignment: .topLeading) {
            Text(examples[index])
                .id(index)
                .transition(.push(from: .bottom))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .foregroundStyle(FiveQColor.secondary)
        .padding(.top, FiveQSpacing.small)
        .padding(.horizontal, FiveQSpacing.xSmall)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.32)) {
                    index = (index + 1) % examples.count
                }
            }
        }
    }
}

@MainActor
struct QuestionComposerView: View {
    @State private var model: QuestionComposerModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isQuestionFocused: Bool

    init(recipientID: UUID, sourceChapterID: UUID?, repository: any QuestionRepository) {
        _model = State(initialValue: QuestionComposerModel(
            recipientID: recipientID,
            sourceChapterID: sourceChapterID,
            repository: repository
        ))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: FiveQSpacing.medium) {
                    VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                        TextEditor(text: $model.text)
                            .focused($isQuestionFocused)
                            .disabled(model.isSending)
                            .scrollContentBackground(.hidden)
                            .frame(height: 150)
                            .foregroundStyle(FiveQColor.ink)
                            .accessibilityLabel("Question")
                            .accessibilityIdentifier("ask.question")
                            .background(alignment: .topLeading) {
                                if model.text.isEmpty {
                                    QuestionExamples(isFollowUp: model.sourceChapterID != nil)
                                }
                            }

                        Divider()
                            .overlay(FiveQColor.divider)

                        HStack {
                            Text("Keep it short and easy to answer in one video clip.")
                                .font(.caption)
                                .foregroundStyle(FiveQColor.secondary)
                            Spacer(minLength: FiveQSpacing.small)
                            Text("\(model.length) / \(FiveQLimits.maximumQuestionLength)")
                                .font(.caption.monospacedDigit())
                                .fixedSize()
                                .foregroundStyle(
                                    model.length > FiveQLimits.maximumQuestionLength
                                        ? FiveQColor.danger
                                        : FiveQColor.secondary
                                )
                                .accessibilityLabel(
                                    "\(model.length) of \(FiveQLimits.maximumQuestionLength) characters"
                                )
                        }
                    }
                    .fiveQCard()

                    if let message = model.message {
                        FiveQInlineNotice(
                            message: message,
                            systemImage: "exclamationmark.triangle.fill",
                            tint: FiveQColor.danger
                        )
                    } else if model.sourceChapterID != nil {
                        FiveQInlineNotice(
                            message: "This follow-up will stay connected to the original video chapter.",
                            systemImage: "arrowshape.turn.up.left"
                        )
                    }
                }
                .frame(maxWidth: 600)
                .padding(FiveQSpacing.large)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(model.sourceChapterID == nil ? "Ask a Question" : "Ask a Follow-Up")
            .navigationBarTitleDisplayMode(.inline)
            .fiveQScreenBackground()
            .onAppear { isQuestionFocused = true }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(model.isSending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task {
                            if await model.send() { dismiss() }
                        }
                    } label: {
                        if model.isSending {
                            ProgressView()
                                .accessibilityLabel("Sending Question")
                        } else {
                            Text("Send")
                        }
                    }
                    .disabled(!model.canSend)
                    .accessibilityIdentifier("ask.send")
                }
            }
        }
        .interactiveDismissDisabled(model.isSending)
    }
}
