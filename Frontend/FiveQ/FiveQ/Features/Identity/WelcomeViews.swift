import FiveQDesign
import FiveQDomain
import Foundation
import SwiftUI

@MainActor
struct SignedOutFlowView: View {
    private enum Destination: Hashable {
        case authentication
    }

    let session: SessionController
    let context: SessionController.SignedOutContext
    @State private var path: [Destination]

    init(session: SessionController, context: SessionController.SignedOutContext) {
        self.session = session
        self.context = context
        _path = State(initialValue: context.startsInAuthentication ? [.authentication] : [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            WelcomeView {
                path.append(.authentication)
            }
            .navigationDestination(for: Destination.self) { destination in
                switch destination {
                case .authentication:
                    AuthFlowView(
                        session: session,
                        callout: context.callout
                    )
                }
            }
        }
        .tint(FiveQColor.action)
    }
}

struct WelcomeView: View {
    let enterAuthentication: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width > 720 && geometry.size.width > geometry.size.height
            let spacing = geometry.size.height < 700 && !wide ? FiveQSpacing.medium : FiveQSpacing.large
            let layout = wide
                ? AnyLayout(HStackLayout(spacing: FiveQSpacing.xxLarge))
                : AnyLayout(VStackLayout(spacing: spacing))

            ScrollView {
                layout {
                    WelcomePreview()
                        .frame(maxWidth: wide ? 348 : min(348, geometry.size.height * 0.42))

                    VStack(spacing: spacing) {
                        FiveQBrandMark(size: 42)
                        VStack(spacing: FiveQSpacing.small) {
                            Text("5 Questions. Real Answers.")
                                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                                .foregroundStyle(FiveQColor.ink)
                            Text("Follow anybody, ask them anything, and receive authentic video replies.")
                                .font(.body)
                                .foregroundStyle(FiveQColor.secondary)
                        }
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                        Button(action: enterAuthentication) {
                            HStack(spacing: FiveQSpacing.small) {
                                Text("Enter 5Q")
                                Image(systemName: "arrow.right")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .fiveQPrimaryAction()
                        .accessibilityIdentifier("welcome.enter")
                    }
                    .frame(maxWidth: 420)
                }
                .padding(FiveQSpacing.large)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollIndicators(.hidden)
        }
        .fiveQScreenBackground()
        .toolbar(.hidden, for: .navigationBar)
    }
}

private struct WelcomePreview: View {
    private static let jackson = ProfileSummary(id: UUID(), handle: "jackson", displayName: "Jackson")
    private static let chris = ProfileSummary(id: UUID(), handle: "chris", displayName: "Chris")
    private let question = "What made you smile today?"

    var body: some View {
        // Scale the real question row and feed labels together as a single illustration.
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                answer(author: Self.jackson, photo: "WelcomeJackson", scale: 0.48)
                    .rotationEffect(.degrees(-5))
                    .offset(x: 12, y: 60)
                answer(author: Self.chris, photo: "WelcomeChris", scale: 0.52)
                    .rotationEffect(.degrees(3))
                    .offset(x: 154, y: 56)

                AnswerQuestionLabel(asker: Self.jackson, text: question, isSelected: true)
                    .frame(width: 244)
                    .fiveQCard(emphasis: true)
                    .shadow(color: .black.opacity(0.10), radius: 14, y: 6)
                    .scaleEffect(0.82, anchor: .topLeading)
                    .offset(x: 34)
            }
            .frame(width: 350, height: 372, alignment: .topLeading)
            .scaleEffect(geometry.size.width / 350, anchor: .topLeading)
        }
        .aspectRatio(350.0 / 372.0, contentMode: .fit)
        .dynamicTypeSize(.large)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Jackson asks, What made you smile today? Chris replies with a video.")
    }

    private func answer(author: ProfileSummary, photo: String, scale: CGFloat) -> some View {
        HStack(alignment: .bottom, spacing: FiveQSpacing.medium) {
            VStack(alignment: .leading, spacing: 10) {
                FeedAuthorLabel(author: author)
                Text(question)
                    .font(.title2.bold())
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: FiveQSpacing.medium) {
                    Label("5 questions", systemImage: "rectangle.stack")
                    Label("85", systemImage: "play.fill")
                }
                .font(.caption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: 14) {
                FeedEngagementLabel(systemImage: "heart.fill", value: 12, tint: .pink)
                FeedEngagementLabel(systemImage: "bubble.left", value: 3)
                FeedEngagementLabel(systemImage: "square.and.arrow.up", value: 1)
                FeedEngagementLabel(systemImage: "speaker.slash.fill")
            }
        }
        .foregroundStyle(.white)
        .padding(FiveQSpacing.large)
        .frame(width: 360, height: 590, alignment: .bottom)
        .background {
            ZStack {
                Image(photo)
                    .resizable()
                    .scaledToFill()
                LinearGradient(colors: [.clear, .black.opacity(0.9)], startPoint: .center, endPoint: .bottom)
            }
        }
        .clipShape(.rect(cornerRadius: 44))
        .shadow(color: .black.opacity(0.16), radius: 24, y: 12)
        .scaleEffect(scale)
        .frame(width: 360 * scale, height: 590 * scale)
    }
}

#Preview {
    WelcomeView {}
}
