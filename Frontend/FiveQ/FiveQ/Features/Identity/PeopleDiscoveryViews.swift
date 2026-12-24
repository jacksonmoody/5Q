import Contacts
import ContactsUI
import FiveQData
import FiveQDesign
import FiveQDomain
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class PeopleSuggestionsModel {
    static let discoveryAttemptedStorageKey = "people.discovery.hasAttempted"

    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case emptyContacts
        case emptyMatches
        case failed(String)
    }

    private(set) var matches: [ProfileSummary] = []
    private(set) var phase: Phase = .idle
    private(set) var authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
    private(set) var followedProfileIDs: Set<UUID> = []
    private(set) var followingProfileIDs: Set<UUID> = []
    private(set) var hasAttemptedDiscovery: Bool

    private let repository: any ProfileRepository
    private let store = CNContactStore()
    private let defaults: UserDefaults
    private var generation = 0

    init(repository: any ProfileRepository, defaults: UserDefaults = .standard) {
        self.repository = repository
        self.defaults = defaults
        hasAttemptedDiscovery = defaults.bool(forKey: Self.discoveryAttemptedStorageKey)
    }

    var canContinueOnboarding: Bool {
        Self.canContinueOnboarding(
            phase: phase,
            authorizationStatus: authorizationStatus
        )
    }

    static func canContinueOnboarding(
        phase: Phase,
        authorizationStatus: CNAuthorizationStatus
    ) -> Bool {
        switch phase {
        case .loaded, .emptyContacts, .emptyMatches, .failed:
            true
        case .idle:
            authorizationStatus == .denied || authorizationStatus == .restricted
        case .loading:
            false
        }
    }

    func loadIfAuthorized() async {
        if authorizationStatus != CNContactStore.authorizationStatus(for: .contacts) {
            reset()
        }
        guard phase == .idle,
              authorizationStatus == .authorized || authorizationStatus == .limited
        else { return }
        await findMatches(requestPermission: false)
    }

    func findMatches(requestPermission: Bool = true) async {
        guard phase != .loading else { return }
        let request = generation
        recordDiscoveryAttempt()
        authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)

        do {
            if authorizationStatus == .notDetermined {
                guard requestPermission else { return }
                _ = try await store.requestAccess(for: .contacts)
                guard request == generation else { return }
                authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
            }

            guard authorizationStatus == .authorized || authorizationStatus == .limited else {
                matches = []
                phase = .idle
                return
            }

            phase = .loading
            let hashes = try await Self.contactNameHashes()
            try Task.checkCancellation()
            guard request == generation else { return }
            guard !hashes.isEmpty else {
                matches = []
                phase = .emptyContacts
                return
            }

            let page = try await repository.matchContacts(nameHashes: hashes)
            try Task.checkCancellation()
            guard request == generation else { return }
            matches = page.items
            phase = matches.isEmpty ? .emptyMatches : .loaded
        } catch {
            guard request == generation else { return }
            authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
            if Task.isCancelled || authorizationStatus == .denied || authorizationStatus == .restricted {
                matches = []
                phase = .idle
            } else {
                phase = .failed("We couldn’t check your contacts right now. Try again in a moment.")
            }
        }
    }

    func follow(_ profile: ProfileSummary) async {
        guard !followedProfileIDs.contains(profile.id),
              followingProfileIDs.insert(profile.id).inserted
        else { return }
        let request = generation
        defer { if request == generation { followingProfileIDs.remove(profile.id) } }

        do {
            let result = try await repository.setFollowing(
                profileID: profile.id,
                following: true
            )
            guard request == generation else { return }
            if result.following {
                followedProfileIDs.insert(profile.id)
                if !matches.isEmpty { phase = .loaded }
            }
        } catch {
            guard request == generation else { return }
            phase = .failed("We found your people, but that follow didn’t go through. Try again.")
        }
    }

    func reset() {
        generation += 1
        matches = []
        phase = .idle
        authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
        followedProfileIDs = []
        followingProfileIDs = []
    }

    func recordDiscoveryAttempt() {
        guard !hasAttemptedDiscovery else { return }
        hasAttemptedDiscovery = true
        defaults.set(true, forKey: Self.discoveryAttemptedStorageKey)
    }

    @concurrent
    private nonisolated static func contactNameHashes() async throws -> [String] {
        let store = CNContactStore()
        let descriptor = CNContactFormatter.descriptorForRequiredKeys(for: .fullName)
        let request = CNContactFetchRequest(keysToFetch: [descriptor])
        var hashes: [String] = []
        var seen: Set<String> = []

        try store.enumerateContacts(with: request) { contact, stop in
            guard let name = CNContactFormatter.string(from: contact, style: .fullName),
                  let hash = ContactNameHasher.hash(name),
                  seen.insert(hash).inserted
            else { return }

            hashes.append(hash)
            if hashes.count == 200 { stop.pointee = true }
        }

        return hashes
    }
}

@MainActor
struct PeopleSuggestionsCard: View {
    enum Style {
        case card
        case onboarding
    }

    let model: PeopleSuggestionsModel
    var style: Style = .card
    var onSelect: ((ProfileSummary) -> Void)?

    @State private var showingContactAccessPicker = false
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        content
            .task { await model.loadIfAuthorized() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await model.loadIfAuthorized() } }
            }
            .contactAccessPicker(isPresented: $showingContactAccessPicker) { _ in
                Task { await model.findMatches(requestPermission: false) }
            }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: FiveQSpacing.medium) {
            if showsInvitation {
                ContactInvitation(onboarding: style == .onboarding) {
                    Task { await model.findMatches() }
                }
            } else {
                PeopleSuggestionsHeading()
            }

            if model.phase == .loading {
                HStack(spacing: FiveQSpacing.small) {
                    ProgressView()
                    Text("Looking for people you know…")
                        .font(.subheadline)
                        .foregroundStyle(FiveQColor.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, FiveQSpacing.small)
            }

            if !model.matches.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(model.matches.enumerated()), id: \.element.id) { index, profile in
                        suggestionRow(profile)

                        if index < model.matches.count - 1 {
                            Divider().overlay(FiveQColor.divider).padding(.leading, 66)
                        }
                    }
                }
            }

            statusContent
            actionContent

            if model.authorizationStatus == .limited {
                Button {
                    model.recordDiscoveryAttempt()
                    showingContactAccessPicker = true
                } label: {
                    Label("Choose More Contacts", systemImage: "person.crop.circle.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .fiveQSecondaryAction()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var showsInvitation: Bool {
        model.authorizationStatus == .notDetermined && model.phase == .idle
    }

    private func suggestionRow(_ profile: ProfileSummary) -> some View {
        ContactSuggestionRow(
            profile: profile,
            followed: model.followedProfileIDs.contains(profile.id),
            pending: model.followingProfileIDs.contains(profile.id),
            onSelect: onSelect,
            follow: { Task { await model.follow(profile) } }
        )
    }

    @ViewBuilder
    private var statusContent: some View {
        switch model.phase {
        case .emptyContacts:
            compactNotice(
                "There aren’t any contacts available to check.",
                systemImage: "person.crop.circle.badge.questionmark"
            )
        case .emptyMatches:
            compactNotice(
                emptyMatchesMessage,
                systemImage: "person.2.slash"
            )
        case .failed(let message):
            FiveQInlineNotice(
                message: failureMessage(message),
                systemImage: "exclamationmark.arrow.triangle.2.circlepath",
                tint: FiveQColor.secondary
            )
        default:
            EmptyView()
        }

        if model.authorizationStatus == .denied {
            compactNotice(
                deniedMessage,
                systemImage: "hand.raised.slash"
            )
        } else if model.authorizationStatus == .restricted {
            compactNotice(
                restrictedMessage,
                systemImage: "hand.raised.slash"
            )
        }
    }

    private var emptyMatchesMessage: String {
        switch style {
        case .card:
            "No contact matches yet. You can still search by handle."
        case .onboarding:
            "We didn’t find anyone from your contacts on 5Q yet."
        }
    }

    private var deniedMessage: String {
        switch style {
        case .card:
            "Contact access is off. Turn it on in Settings, or search by handle instead."
        case .onboarding:
            "Contact access is off. You can find people later."
        }
    }

    private var restrictedMessage: String {
        switch style {
        case .card:
            "Contact access is restricted on this device. You can still search by handle."
        case .onboarding:
            "Contact access is restricted on this device. You can find people later."
        }
    }

    private func failureMessage(_ message: String) -> String {
        switch style {
        case .card:
            message
        case .onboarding:
            model.matches.isEmpty
                ? "We couldn’t check your contacts right now. You can continue and find people later."
                : message
        }
    }

    @ViewBuilder
    private var actionContent: some View {
        if model.authorizationStatus == .notDetermined && isFailure {
            Button("Try Again") { Task { await model.findMatches() } }
                .fiveQSecondaryAction()
        } else if model.authorizationStatus == .denied {
            if shouldShowOpenSettings {
                Button {
                    model.recordDiscoveryAttempt()
                    guard let settingsURL = URL(string: UIApplication.openSettingsURLString) else { return }
                    openURL(settingsURL)
                } label: {
                    Label("Open Settings", systemImage: "gear")
                        .frame(maxWidth: .infinity)
                }
                .fiveQSecondaryAction()
            }
        } else if model.authorizationStatus == .authorized || model.authorizationStatus == .limited {
            if shouldShowCheckAgain {
                Button {
                    Task { await model.findMatches(requestPermission: false) }
                } label: {
                    Label("Check Again", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .fiveQSecondaryAction()
                .disabled(model.phase == .loading)
            }
        }
    }

    private var isFailure: Bool {
        if case .failed = model.phase { return true }
        return false
    }

    private var shouldShowCheckAgain: Bool {
        switch style {
        case .card:
            model.phase == .emptyContacts
                || model.phase == .emptyMatches
                || isFailure
        case .onboarding:
            false
        }
    }

    private var shouldShowOpenSettings: Bool {
        switch style {
        case .card:
            true
        case .onboarding:
            false
        }
    }

    private func compactNotice(_ message: String, systemImage: String) -> some View {
        Label(message, systemImage: systemImage)
            .font(.footnote)
            .foregroundStyle(FiveQColor.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ContactInvitation: View {
    let onboarding: Bool
    let findContacts: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            ContactPortraits()
                .scaleEffect(onboarding ? 1.2 : 1)
                .padding(.vertical, onboarding ? 18 : 2)

            VStack(spacing: 6) {
                PeopleSuggestionsHeading()
                Text("Find people you know on 5Q!")
                    .font(.subheadline)
                    .foregroundStyle(FiveQColor.secondary)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)

            Button(action: findContacts) {
                Text("Find Contacts")
                    .font(.system(.body, design: .rounded, weight: .bold))
                    .padding(.horizontal, FiveQSpacing.medium)
                    .frame(maxWidth: onboarding ? .infinity : nil, minHeight: 44)
                    .foregroundStyle(FiveQColor.onAction)
                    .background(FiveQColor.action, in: .capsule)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("contacts.find")
        }
        .padding(.horizontal, onboarding ? 0 : 20)
        .padding(.vertical, onboarding ? 12 : 24)
        .frame(maxWidth: .infinity)
        .background {
            if !onboarding {
                RoundedRectangle(cornerRadius: FiveQRadius.large, style: .continuous)
                    .fill(LinearGradient(colors: [FiveQColor.wash, FiveQColor.surface],
                                         startPoint: .top, endPoint: .bottom))
                    .strokeBorder(FiveQColor.divider, lineWidth: 1)
            }
        }
    }
}

private struct ContactPortraits: View {
    var body: some View {
        ZStack {
            HStack(spacing: 40) {
                portrait(.indigo, size: 46)
                portrait(.orange, size: 46)
            }
            .offset(y: 5)
            portrait(FiveQColor.action, size: 54)
                .profilePortraitRing()
                .background(FiveQColor.canvas, in: .circle)
        }
        .accessibilityHidden(true)
    }

    private func portrait(_ color: Color, size: CGFloat) -> some View {
        Circle()
            .fill(FiveQColor.surface)
            .overlay {
                Circle().fill(color.opacity(0.14))
                Image(systemName: "person.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(color)
                    .frame(width: size * 0.75)
                    .offset(y: size * 0.14)
            }
            .clipShape(.circle)
            .frame(width: size, height: size)
    }
}

private struct PeopleSuggestionsHeading: View {
    var body: some View {
        Text("People You May Know")
            .font(.system(.title3, design: .rounded, weight: .bold))
            .foregroundStyle(FiveQColor.ink)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct ContactSuggestionRow: View {
    let profile: ProfileSummary
    let followed: Bool
    let pending: Bool
    let onSelect: ((ProfileSummary) -> Void)?
    let follow: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: FiveQSpacing.small) {
                identity.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                action.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                identity
                action
                    .padding(.leading, 66)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 12)
    }

    private var contact: some View {
        HStack(spacing: 14) {
            FiveQAvatar(imageURL: profile.avatarURL, name: profile.displayName, size: 52)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(profile.displayName)
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                    .foregroundStyle(FiveQColor.ink)
                Text("@\(profile.handle)")
                    .font(.subheadline)
                    .foregroundStyle(FiveQColor.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .truncationMode(.middle)
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var identity: some View {
        if let onSelect {
            Button { onSelect(profile) } label: {
                contact
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("contacts.profile.\(profile.handle)")
        } else {
            contact
        }
    }

    @ViewBuilder
    private var action: some View {
        if followed {
            Label("Following", systemImage: "checkmark")
                .font(.system(.subheadline, design: .rounded, weight: .semibold))
                .foregroundStyle(FiveQColor.action)
                .frame(minHeight: 44)
                .accessibilityIdentifier("contacts.following.\(profile.handle)")
        } else if pending {
            ProgressView("Following…")
                .labelsHidden()
                .frame(minWidth: 44, minHeight: 44)
        } else {
            Button(action: follow) {
                Text("Follow")
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                    .foregroundStyle(FiveQColor.onAction)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 40)
                    .background(FiveQColor.action, in: .capsule)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Follow @\(profile.handle)")
            .accessibilityIdentifier("contacts.follow.\(profile.handle)")
        }
    }
}

#Preview("Find contacts", traits: .sizeThatFitsLayout) {
    ContactInvitation(onboarding: false, findContacts: {})
        .padding(20)
        .frame(width: 390)
        .background(FiveQColor.canvas)
}

#Preview("People You May Know", traits: .sizeThatFitsLayout) {
    VStack(alignment: .leading, spacing: FiveQSpacing.medium) {
        PeopleSuggestionsHeading()
        VStack(spacing: 0) {
            ContactSuggestionRow(
                profile: ProfileSummary(id: UUID(), handle: "camera_friend", displayName: "Camera Friend"),
                followed: true, pending: false, onSelect: { _ in }, follow: {}
            )
            Divider().overlay(FiveQColor.divider).padding(.leading, 66)
            ContactSuggestionRow(
                profile: ProfileSummary(id: UUID(), handle: "avery", displayName: "Avery Chen"),
                followed: false, pending: false, onSelect: { _ in }, follow: {}
            )
        }
    }
    .padding(20)
    .frame(width: 390)
    .background(FiveQColor.canvas)
}

#Preview("Long contact names", traits: .sizeThatFitsLayout) {
    ContactSuggestionRow(
        profile: ProfileSummary(id: UUID(), handle: "alexandra_montgomery", displayName: "Alexandra Montgomery"),
        followed: false, pending: false, onSelect: { _ in }, follow: {}
    )
    .padding(20)
    .frame(width: 320)
    .background(FiveQColor.canvas)
    .environment(\.dynamicTypeSize, .xxLarge)
    .preferredColorScheme(.dark)
}
