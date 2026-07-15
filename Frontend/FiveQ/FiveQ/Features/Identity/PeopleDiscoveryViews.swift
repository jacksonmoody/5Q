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
        authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
        guard phase == .idle,
              authorizationStatus == .authorized || authorizationStatus == .limited
        else { return }
        await findMatches(requestPermission: false)
    }

    func findMatches(requestPermission: Bool = true) async {
        guard phase != .loading else { return }
        recordDiscoveryAttempt()
        authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)

        do {
            if authorizationStatus == .notDetermined {
                guard requestPermission else { return }
                _ = try await store.requestAccess(for: .contacts)
                authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
            }

            guard authorizationStatus == .authorized || authorizationStatus == .limited else {
                phase = .idle
                return
            }

            phase = .loading
            let hashes = try contactNameHashes()
            guard !hashes.isEmpty else {
                matches = []
                phase = .emptyContacts
                return
            }

            let page = try await repository.matchContacts(nameHashes: hashes)
            matches = page.items
            phase = matches.isEmpty ? .emptyMatches : .loaded
        } catch {
            phase = .failed("We couldn’t check your contacts right now. Try again in a moment.")
        }
    }

    func follow(_ profile: ProfileSummary) async {
        guard !followedProfileIDs.contains(profile.id),
              followingProfileIDs.insert(profile.id).inserted
        else { return }
        defer { followingProfileIDs.remove(profile.id) }

        do {
            let result = try await repository.setFollowing(
                profileID: profile.id,
                following: true
            )
            if result.following { followedProfileIDs.insert(profile.id) }
        } catch {
            phase = .failed("We found your people, but that follow didn’t go through. Try again.")
        }
    }

    func reset() {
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

    private func contactNameHashes() throws -> [String] {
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

    var body: some View {
        Group {
            switch style {
            case .card:
                content
                    .fiveQCard(emphasis: true)
            case .onboarding:
                content
            }
        }
        .task { await model.loadIfAuthorized() }
        .contactAccessPicker(isPresented: $showingContactAccessPicker) { _ in
            Task { await model.findMatches(requestPermission: false) }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: FiveQSpacing.medium) {
            header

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
                            Divider().overlay(FiveQColor.divider)
                        }
                    }
                }
                .padding(.horizontal, FiveQSpacing.medium)
                .background(FiveQColor.surface, in: .rect(cornerRadius: FiveQRadius.medium))
                .overlay {
                    RoundedRectangle(cornerRadius: FiveQRadius.medium, style: .continuous)
                        .stroke(FiveQColor.divider, lineWidth: 1)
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

    @ViewBuilder
    private var header: some View {
        switch style {
        case .card:
            HStack(alignment: .top, spacing: FiveQSpacing.medium) {
                Image(systemName: "person.2.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(FiveQColor.action)
                    .frame(width: 46, height: 46)
                    .background(FiveQColor.surface, in: .circle)
                    .overlay { Circle().stroke(FiveQColor.divider, lineWidth: 1) }

                VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
                    Text("People You May Know")
                        .font(.headline)
                        .foregroundStyle(FiveQColor.ink)
                    Text("Connect with other people in your contacts using 5Q!")
                        .font(.footnote)
                        .foregroundStyle(FiveQColor.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        case .onboarding:
            EmptyView()
        }
    }

    @ViewBuilder
    private func suggestionRow(_ profile: ProfileSummary) -> some View {
        HStack(spacing: FiveQSpacing.small) {
            if let onSelect {
                Button { onSelect(profile) } label: {
                    ProfileSummaryRow(profile: profile)
                }
                .buttonStyle(.plain)
            } else {
                ProfileSummaryRow(profile: profile)
            }

            Button {
                Task { await model.follow(profile) }
            } label: {
                if model.followingProfileIDs.contains(profile.id) {
                    ProgressView().controlSize(.small)
                } else if model.followedProfileIDs.contains(profile.id) {
                    Label("Following", systemImage: "checkmark")
                } else {
                    Text("Follow")
                }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(FiveQColor.action)
            .disabled(
                model.followedProfileIDs.contains(profile.id)
                    || model.followingProfileIDs.contains(profile.id)
            )
        }
        .padding(.vertical, FiveQSpacing.small)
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
        if model.authorizationStatus == .notDetermined {
            if shouldShowFindContacts {
                findContactsButton
            }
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

    @ViewBuilder
    private var findContactsButton: some View {
        switch style {
        case .card:
            findContactsButtonContent
                .fiveQPrimaryAction()
        case .onboarding:
            findContactsButtonContent
                .fiveQPrimaryAction()
                .frame(maxWidth: .infinity)
        }
    }

    private var findContactsButtonContent: some View {
        Button {
            Task { await model.findMatches() }
        } label: {
            findContactsButtonLabel
        }
        .disabled(model.phase == .loading)
    }

    @ViewBuilder
    private var findContactsButtonLabel: some View {
        switch style {
        case .card:
            Label("Find People I Know", systemImage: "person.badge.plus")
                .frame(maxWidth: .infinity)
        case .onboarding:
            Label("Find People I Know", systemImage: "person.badge.plus")
                .frame(maxWidth: .infinity)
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

    private var shouldShowFindContacts: Bool {
        switch style {
        case .card:
            true
        case .onboarding:
            model.phase == .idle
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
