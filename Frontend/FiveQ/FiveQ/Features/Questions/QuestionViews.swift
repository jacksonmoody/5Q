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
                    if !following.profiles.isEmpty {
                        Text("Who will you \(Text("ask?").foregroundStyle(FiveQColor.action))")
                            .font(.system(.title, design: .rounded, weight: .bold))
                            .foregroundStyle(FiveQColor.ink)
                            .accessibilityAddTraits(.isHeader)
                    }
                    followedPeople
                    if following.hasLoaded && following.profiles.isEmpty && following.errorMessage == nil {
                        searchHint
                    }
                    if showSuggestions {
                        Divider().padding(.vertical, FiveQSpacing.small)
                        PeopleSuggestionsCard(model: suggestions) { profile in
                            if selectingProfileID == nil { selectingProfileID = profile.id }
                        }
                    }
                } else {
                    searchResults
                }
            }
            // The same profile can be in both lists, with different actions.
            // Start a fresh stack when switching between following and search.
            .id(normalizedQuery.isEmpty)
            .frame(maxWidth: 620)
            .padding(.horizontal, 20)
            .padding(.vertical, FiveQSpacing.large)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Ask")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                FiveQBrandMark(size: 22).accessibilityLabel("5Q")
            }
        }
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
        } else if let message = following.errorMessage, following.profiles.isEmpty {
            retryRow(message: message) { await following.reload() }
        } else {
            ForEach(following.profiles) { profile in
                Button {
                    router.sheet = .ask(recipient: profile, sourceChapterID: nil)
                } label: {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: FiveQSpacing.small) {
                            QuestionRecipient(profile: profile)
                                .fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 0)
                            askAction
                        }
                        HStack(spacing: FiveQSpacing.small) {
                            QuestionRecipient(profile: profile)
                            askAction.labelStyle(.iconOnly)
                        }
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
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

    private var askAction: some View {
        Label("Ask", systemImage: "plus.bubble.fill")
            .font(.system(.subheadline, design: .rounded, weight: .bold))
            .foregroundStyle(FiveQColor.onAction)
            .padding(.horizontal, 14)
            .frame(minHeight: 40)
            .background(FiveQColor.action, in: .capsule)
            .fixedSize()
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var searchResults: some View {
        Text("Search results")
            .font(.system(.title3, design: .rounded, weight: .bold))
            .foregroundStyle(FiveQColor.ink)
            .accessibilityAddTraits(.isHeader)

        if search.isLoading {
            HStack(spacing: FiveQSpacing.small) {
                ProgressView()
                Text("Searching profiles…")
                    .foregroundStyle(FiveQColor.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, FiveQSpacing.xLarge)
        } else if let message = search.errorMessage, search.results.isEmpty {
            retryRow(message: message) { await search.search(query) }
        } else if search.results.isEmpty {
            FiveQEmptyStateView(
                title: "No Profiles Found",
                message: "No one matches “\(normalizedQuery)” yet.",
                systemImage: "person.crop.circle.badge.questionmark"
            )
            .frame(maxWidth: .infinity)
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
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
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
                Text("Who will you ask?")
                    .font(.system(.title3, design: .rounded, weight: .bold))
                    .foregroundStyle(FiveQColor.ink)
                Text("Find someone by handle and follow them to ask a question.")
                    .font(.subheadline)
                    .foregroundStyle(FiveQColor.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
                router.sheet = .ask(recipient: detail.summary, sourceChapterID: nil)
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

private struct QuestionRecipient: View {
    let profile: ProfileSummary

    var body: some View {
        HStack(spacing: 14) {
            FiveQAvatar(imageURL: profile.avatarURL, name: profile.displayName, size: 54)
                .profilePortraitRing()
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(profile.displayName)
                    .font(.system(.headline, design: .rounded, weight: .bold))
                    .foregroundStyle(FiveQColor.ink)
                    .lineLimit(2)
                Text("@\(profile.handle)")
                    .font(.subheadline)
                    .foregroundStyle(FiveQColor.secondary)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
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
                .transition(.opacity)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .foregroundStyle(FiveQColor.secondary)
        .padding(.top, FiveQSpacing.small)
        .padding(.horizontal, FiveQSpacing.small)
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
    private let recipient: ProfileSummary
    @State private var model: QuestionComposerModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isQuestionFocused: Bool
    @ScaledMetric(relativeTo: .title2) private var questionHeight: CGFloat = 164

    init(recipient: ProfileSummary, sourceChapterID: UUID?, repository: any QuestionRepository) {
        self.recipient = recipient
        _model = State(initialValue: QuestionComposerModel(
            recipientID: recipient.id,
            sourceChapterID: sourceChapterID,
            repository: repository
        ))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: FiveQSpacing.medium) {
                    QuestionRecipient(profile: recipient)

                    TextEditor(text: $model.text)
                        .focused($isQuestionFocused)
                        .disabled(model.isSending)
                        .scrollContentBackground(.hidden)
                        .frame(height: min(questionHeight, 260))
                        .foregroundStyle(FiveQColor.ink)
                        .accessibilityLabel("Question")
                        .accessibilityIdentifier("ask.question")
                        .background(alignment: .topLeading) {
                            if model.text.isEmpty {
                                QuestionExamples(isFollowUp: model.sourceChapterID != nil)
                            }
                        }
                        .font(.system(.title2, design: .rounded, weight: .semibold))
                        .padding(.horizontal, -5)

                    Divider()
                    HStack(alignment: .firstTextBaseline) {
                        if model.length > FiveQLimits.maximumQuestionLength {
                            Text("Shorten your question to send.")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: FiveQSpacing.small)
                        Text("\(model.length) / \(FiveQLimits.maximumQuestionLength)")
                            .monospacedDigit()
                            .fixedSize()
                            .accessibilityLabel("\(model.length) of \(FiveQLimits.maximumQuestionLength) characters")
                    }
                    .font(.footnote)
                    .foregroundStyle(model.length > FiveQLimits.maximumQuestionLength
                                     ? FiveQColor.danger : FiveQColor.secondary)

                    if let message = model.message {
                        FiveQInlineNotice(
                            message: message,
                            systemImage: "exclamationmark.triangle.fill",
                            tint: FiveQColor.danger
                        )
                    } else if model.sourceChapterID != nil {
                        FiveQInlineNotice(
                            message: "Linked to the original answer.",
                            systemImage: "arrowshape.turn.up.left"
                        )
                    }
                }
                .frame(maxWidth: 600)
                .padding(.horizontal, 20)
                .padding(.vertical, FiveQSpacing.large)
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
