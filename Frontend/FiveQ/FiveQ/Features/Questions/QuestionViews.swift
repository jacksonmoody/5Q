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

    private let repository: any ProfileRepository
    private var nextCursor: String?

    init(repository: any ProfileRepository) {
        self.repository = repository
    }

    func load() async {
        guard profiles.isEmpty, !isLoading else { return }
        await reload()
    }

    func reload() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let page = try await repository.following(cursor: nil, limit: 25)
            profiles = page.items
            nextCursor = page.nextCursor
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
                    PeopleSuggestionsCard(model: suggestions) { profile in
                        select(profile)
                    }
                    searchHint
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
        .task { await following.load() }
        .task(id: query) { await search.search(query) }
        .onChange(of: suggestions.followedProfileIDs) { _, _ in
            Task { await following.reload() }
        }
        .refreshable { await following.reload() }
        .fiveQScreenBackground()
    }

    @ViewBuilder
    private var followedPeople: some View {
        FiveQSectionHeader(
            "People You Follow",
            message: "Choose someone to ask a question."
        )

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
        } else if following.profiles.isEmpty {
            FiveQEmptyStateView(
                title: "Follow Someone to Ask",
                message: "Search by handle or check your contact suggestions below.",
                systemImage: "person.badge.plus"
            )
            .frame(maxWidth: .infinity)
            .fiveQCard()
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

@MainActor
@Observable
final class InboxModel {
    var selectedBox = QuestionInbox.received
    var questions: [Question] = []
    var notifications: [AppNotification] = []
    var isLoading = false
    var isLoadingMore = false
    var message: String?

    private let repository: any QuestionRepository
    private let notificationRepository: any NotificationRepository
    private var nextQuestionCursor: String?
    private var nextNotificationCursor: String?

    init(
        repository: any QuestionRepository,
        notifications: any NotificationRepository
    ) {
        self.repository = repository
        notificationRepository = notifications
    }

    func loadQuestions() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let box = selectedBox
            let page = try await repository.inbox(box, cursor: nil, limit: 50)
            guard selectedBox == box else { return }
            questions = page.items
            nextQuestionCursor = page.nextCursor
            message = nil
        } catch {
            message = "Questions could not be loaded."
        }
    }

    func loadNotifications() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await notificationRepository.notifications(cursor: nil, limit: 50)
            notifications = page.items
            nextNotificationCursor = page.nextCursor
            message = nil
        } catch {
            message = "Activity could not be loaded."
        }
    }

    func loadMoreQuestionsIfNeeded(after question: Question) async {
        guard question.id == questions.last?.id,
              let cursor = nextQuestionCursor,
              !isLoadingMore
        else { return }
        let box = selectedBox
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await repository.inbox(box, cursor: cursor, limit: 50)
            guard selectedBox == box else { return }
            let knownIDs = Set(questions.map(\.id))
            questions.append(contentsOf: page.items.filter { !knownIDs.contains($0.id) })
            nextQuestionCursor = page.nextCursor
        } catch {
            guard selectedBox == box else { return }
            message = "More questions could not be loaded."
        }
    }

    func loadMoreNotificationsIfNeeded(after notification: AppNotification) async {
        guard notification.id == notifications.last?.id,
              let cursor = nextNotificationCursor,
              !isLoadingMore
        else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await notificationRepository.notifications(cursor: cursor, limit: 50)
            let knownIDs = Set(notifications.map(\.id))
            notifications.append(contentsOf: page.items.filter { !knownIDs.contains($0.id) })
            nextNotificationCursor = page.nextCursor
        } catch {
            message = "More activity could not be loaded."
        }
    }

    func decline(_ question: Question) async {
        do {
            let updated = try await repository.decline(id: question.id)
            replace(updated)
        } catch { message = "The question could not be declined." }
    }

    func withdraw(_ question: Question) async {
        do {
            let updated = try await repository.withdraw(id: question.id)
            replace(updated)
        } catch { message = "The question could not be withdrawn." }
    }

    private func replace(_ question: Question) {
        guard let index = questions.firstIndex(where: { $0.id == question.id }) else { return }
        questions[index] = question
    }
}

@MainActor
struct InboxView: View {
    private enum SectionMode: String, CaseIterable, Identifiable {
        case received = "Received"
        case sent = "Sent"
        case activity = "Activity"
        var id: Self { self }

        var systemImage: String {
            switch self {
            case .received: "tray.and.arrow.down.fill"
            case .sent: "paperplane.fill"
            case .activity: "bell.fill"
            }
        }

        var accessibilityIdentifier: String {
            switch self {
            case .received: "inbox.section.received"
            case .sent: "inbox.section.sent"
            case .activity: "inbox.section.activity"
            }
        }
    }

    let dependencies: AppDependencies
    let highlightedQuestionID: UUID?
    @State private var model: InboxModel
    @State private var mode = SectionMode.received
    @State private var savedDrafts: [EditRecipe] = []
    @Environment(TabRouter.self) private var router

    init(
        dependencies: AppDependencies,
        highlightedQuestionID: UUID? = nil
    ) {
        self.dependencies = dependencies
        self.highlightedQuestionID = highlightedQuestionID
        _model = State(initialValue: InboxModel(
            repository: dependencies.repository,
            notifications: dependencies.repository
        ))
    }

    var body: some View {
        List {
            FiveQChoiceDeck(
                "Inbox section",
                selection: $mode,
                choices: SectionMode.allCases.map { option in
                    FiveQChoice(
                        value: option,
                        title: option.rawValue,
                        systemImage: option.systemImage,
                        accessibilityIdentifier: option.accessibilityIdentifier
                    )
                }
            )
            .accessibilityIdentifier("inbox.section-picker")
            .listRowInsets(EdgeInsets(
                top: FiveQSpacing.large,
                leading: FiveQSpacing.medium,
                bottom: FiveQSpacing.small,
                trailing: FiveQSpacing.medium
            ))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            if mode == .received, !savedDrafts.isEmpty {
                Section {
                    ForEach(savedDrafts) { draft in
                        Button {
                            router.navigate(to: .creator(draft.id))
                        } label: {
                            SavedDraftRow(draft: draft)
                        }
                        .buttonStyle(.plain)
                        .fiveQListRow()
                    }
                } header: {
                    FiveQSectionHeader("Saved Drafts", message: "Pick up where you left off.")
                }
            }

            if model.isLoading {} else if mode == .activity {
                if model.notifications.isEmpty {
                    FiveQEmptyStateView(
                        title: "No Activity Yet",
                        message: "Start asking and answering questions to get started!",
                        systemImage: "bell"
                    )
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                ForEach(model.notifications) { notification in
                    NotificationRow(notification: notification)
                        .fiveQListRow(emphasis: notification.readAt == nil)
                        .task { await model.loadMoreNotificationsIfNeeded(after: notification) }
                }
            } else {
                if model.questions.isEmpty {
                    FiveQEmptyStateView(
                        title: mode == .received ? "No Questions Received" : "No Questions Asked",
                        message: mode == .received
                            ? "Questions from people who follow you will appear here."
                            : "Questions you send will appear here.",
                        systemImage: "tray"
                    )
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                ForEach(model.questions) { question in
                    QuestionRow(
                        question: question,
                        box: model.selectedBox,
                        onDecline: { Task { await model.decline(question) } },
                        onWithdraw: { Task { await model.withdraw(question) } }
                    )
                    .fiveQListRow(emphasis: question.id == highlightedQuestionID)
                    .task { await model.loadMoreQuestionsIfNeeded(after: question) }
                }
            }

            if let message = model.message {
                FiveQInlineNotice(
                    message: message,
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .red
                )
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Inbox")
        .fiveQScreenBackground()
        .toolbar {
            if mode == .received, model.questions.contains(where: { $0.state == .pending }) {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        router.navigate(to: .creator(nil))
                    } label: {
                        Label("Create Video", systemImage: "plus")
                    }
                }
            }
        }
        .task(id: mode) {
            switch mode {
            case .received:
                model.selectedBox = .received
                loadSavedDrafts()
                await model.loadQuestions()
                if let highlightedQuestionID,
                   !model.questions.contains(where: { $0.id == highlightedQuestionID })
                {
                    mode = .sent
                }
            case .sent:
                model.selectedBox = .sent
                await model.loadQuestions()
            case .activity:
                await model.loadNotifications()
            }
        }
        .refreshable {
            if mode == .activity { await model.loadNotifications() }
            else { await model.loadQuestions() }
        }
    }

    private func loadSavedDrafts() {
        do {
            let completedRecipeIDs = Set(
                try dependencies.persistence.publishJobs()
                    .filter { $0.stage == .succeeded }
                    .map(\.recipeID)
            )
            savedDrafts = try dependencies.persistence.recipes()
                .filter { !completedRecipeIDs.contains($0.id) }
        } catch {
            savedDrafts = []
        }
    }
}

private struct SavedDraftRow: View {
    let draft: EditRecipe

    var body: some View {
        HStack(spacing: FiveQSpacing.medium) {
            Image(systemName: "film.stack")
                .font(.body.weight(.semibold))
                .foregroundStyle(FiveQColor.action)
                .frame(width: 42, height: 42)
                .background(FiveQColor.wash, in: .rect(cornerRadius: FiveQRadius.small))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(FiveQColor.ink)

                Text("Updated \(draft.updatedAt, style: .relative)")
                    .font(.caption)
                    .foregroundStyle(FiveQColor.secondary)
            }

            Spacer(minLength: FiveQSpacing.small)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(FiveQColor.secondary)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var title: String {
        guard !draft.chapters.isEmpty else { return "Unfinished Video" }
        return "\(draft.chapters.count) Chapter\(draft.chapters.count == 1 ? "" : "s") Ready to Edit"
    }
}

private struct QuestionRow: View {
    let question: Question
    let box: QuestionInbox
    let onDecline: () -> Void
    let onWithdraw: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: FiveQSpacing.medium) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: FiveQSpacing.small) {
                    ProfileSummaryRow(profile: counterpart)
                    Spacer(minLength: FiveQSpacing.small)
                    timestamp
                }

                VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                    ProfileSummaryRow(profile: counterpart)
                    timestamp
                }
            }

            Text(question.text)
                .font(.body)
                .foregroundStyle(FiveQColor.ink)
                .fixedSize(horizontal: false, vertical: true)

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                    statusBadge
                    pendingAction
                }
            } else {
                HStack(spacing: FiveQSpacing.small) {
                    statusBadge
                    Spacer(minLength: FiveQSpacing.small)
                    pendingAction
                }
            }
        }
        .padding(.vertical, FiveQSpacing.small)
    }

    private var counterpart: ProfileSummary {
        box == .received ? question.asker : question.recipient
    }

    private var timestamp: some View {
        Text(question.createdAt, style: .relative)
            .font(.caption)
            .foregroundStyle(FiveQColor.secondary)
            .fixedSize(horizontal: true, vertical: false)
    }

    private var statusBadge: some View {
        FiveQStatusBadge(text: statusText, tint: statusTint)
    }

    @ViewBuilder
    private var pendingAction: some View {
        if question.state == .pending {
            if box == .received {
                Button("Decline", role: .destructive, action: onDecline)
                    .accessibilityLabel("Decline question from \(question.asker.displayName)")
            } else {
                Button("Withdraw", role: .destructive, action: onWithdraw)
                    .accessibilityLabel("Withdraw question to \(question.recipient.displayName)")
            }
        }
    }

    private var statusText: String {
        switch question.state {
        case .pending: "Pending"
        case .answered: "Answered"
        case .declined: "Declined"
        case .withdrawn: "Withdrawn"
        }
    }

    private var statusTint: Color {
        switch question.state {
        case .pending: FiveQColor.action
        case .answered: .green
        case .declined: .orange
        case .withdrawn: FiveQColor.secondary
        }
    }
}

private struct NotificationRow: View {
    let notification: AppNotification
    var body: some View {
        HStack(spacing: FiveQSpacing.medium) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(FiveQColor.action)
                .frame(width: 40, height: 40)
                .background(FiveQColor.wash, in: .circle)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
                Text(label)
                    .foregroundStyle(FiveQColor.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(notification.createdAt, style: .relative)
                    .font(.caption)
                    .foregroundStyle(FiveQColor.secondary)
            }

            Spacer(minLength: FiveQSpacing.small)

            if notification.readAt == nil {
                Image(systemName: "circle.fill")
                    .font(.system(size: 7))
                    .foregroundStyle(FiveQColor.action)
                    .accessibilityLabel("Unread")
            }
        }
        .padding(.vertical, FiveQSpacing.xSmall)
        .accessibilityElement(children: .combine)
    }

    private var label: String {
        let actor = notification.actor?.displayName ?? "Someone"
        return switch notification.type {
        case .follow: "\(actor) followed you"
        case .questionReceived: "\(actor) asked a question"
        case .questionDeclined: "A question was declined"
        case .questionWithdrawn: "A question was withdrawn"
        case .reelPublished: "\(actor) published an answer"
        case .like: "\(actor) liked a video"
        case .comment: "\(actor) commented on a video"
        }
    }

    private var icon: String {
        switch notification.type {
        case .follow: "person.badge.plus"
        case .questionReceived, .questionDeclined, .questionWithdrawn: "questionmark.bubble"
        case .reelPublished: "play.rectangle"
        case .like: "heart"
        case .comment: "bubble"
        }
    }
}
