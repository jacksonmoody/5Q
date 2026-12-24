import FiveQDomain
import Observation
import SwiftUI

enum AppTab: String, CaseIterable, Hashable, Identifiable, Sendable {
    case home
    case ask
    case answer
    case me

    var id: Self { self }

    var title: String {
        switch self {
        case .home: "Home"
        case .ask: "Ask"
        case .answer: "Answer"
        case .me: "Me"
        }
    }

    var systemImage: String {
        switch self {
        case .home: "house"
        case .ask: "plus.bubble"
        case .answer: "video"
        case .me: "person.crop.circle"
        }
    }
}

enum AppSheet: Hashable, Identifiable, Sendable {
    case ask(recipient: ProfileSummary, sourceChapterID: UUID?)
    case editProfile

    var id: String {
        switch self {
        case .ask: "ask"
        case .editProfile: "profile"
        }
    }
}

@MainActor
@Observable
final class TabRouter {
    var path: [FiveQRoute] = []
    var sheet: AppSheet?

    func navigate(to route: FiveQRoute) { path.append(route) }
    func reset() {
        path.removeAll()
        sheet = nil
    }
}

@MainActor
struct DeepLinkResolution {
    let tab: AppTab
    let route: FiveQRoute

    init?(url: URL) {
        guard let route = FiveQRoute(url: url) else { return nil }
        self.route = route
        switch route {
        case .profile, .followers, .following: tab = .ask
        case .reel: tab = .home
        case .question, .creator: tab = .answer
        case .settings: tab = .me
        }
    }
}
