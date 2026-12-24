import FiveQDesign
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
    @State private var isFloating = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        GeometryReader { geometry in
            let scale = min(1, geometry.size.width / 350)

            ZStack {
                Circle()
                    .fill(FiveQColor.action.opacity(0.09))
                    .frame(width: 258, height: 258)
                    .offset(x: 42, y: isFloating ? -6 : 3)
                    .scaleEffect(isFloating ? 1.035 : 0.97)

                Capsule()
                    .fill(FiveQColor.action.opacity(0.2))
                    .frame(width: 145, height: 2)
                    .rotationEffect(.degrees(-12))
                    .offset(x: -33, y: -53)

                WelcomeReelPreviewCard(
                    name: "Jackson",
                    duration: "0:31",
                    photo: "WelcomeJackson",
                    compact: true
                )
                .frame(width: 146, height: 222)
                .rotationEffect(.degrees(isFloating ? 7 : 10))
                .offset(x: 92, y: isFloating ? 12 : 23)
                .opacity(0.86)
                .zIndex(0)

                WelcomeReelPreviewCard(
                    name: "Chris",
                    duration: "0:42",
                    photo: "WelcomeChris",
                    compact: false
                )
                .frame(width: 188, height: 282)
                .rotationEffect(.degrees(isFloating ? -0.8 : 1.2))
                .offset(x: 34, y: isFloating ? -1 : 8)
                .scaleEffect(isFloating ? 1.012 : 0.992)
                .zIndex(1)

                WelcomeQuestionBubble()
                    .offset(x: -86, y: isFloating ? -66 : -56)
                    .zIndex(2)
            }
            .frame(width: 350, height: 310)
            .scaleEffect(scale)
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .aspectRatio(350.0 / 310.0, contentMode: .fit)
        .onAppear { updateMotion() }
        .onChange(of: reduceMotion) { _, _ in updateMotion() }
        .onChange(of: scenePhase) { _, _ in updateMotion() }
        .allowsHitTesting(false)
        .dynamicTypeSize(.xSmall ... .large)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Jackson asks, What made you smile today? Chris replies with a video.")
    }

    private func updateMotion() {
        guard !reduceMotion, scenePhase == .active else {
            withAnimation(.easeOut(duration: 0.25)) { isFloating = false }
            return
        }

        withAnimation(.easeInOut(duration: 5.2).repeatForever(autoreverses: true)) {
            isFloating = true
        }
    }
}

private struct WelcomeReelPreviewCard: View {
    let name: String
    let duration: String
    let photo: String
    let compact: Bool

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(
                colors: [.clear, .black.opacity(0.84)],
                startPoint: .center,
                endPoint: .bottom
            )

            VStack(alignment: .leading, spacing: compact ? 7 : 10) {
                HStack(spacing: 6) {
                    Spacer(minLength: 0)

                    Circle()
                        .fill(FiveQColor.danger)
                        .frame(width: 7, height: 7)
                }
                .font(.caption2.weight(.bold))

                Spacer(minLength: 0)

                HStack(spacing: compact ? 7 : 9) {
                    FiveQAvatar(
                        imageURL: nil,
                        name: name,
                        size: compact ? 28 : 34
                    )

                    VStack(alignment: .leading, spacing: 1) {
                        Text(name)
                            .font((compact ? Font.caption : Font.subheadline).weight(.semibold))
                        if !compact {
                            Text("answers Jackson")
                                .font(.caption2)
                                .foregroundStyle(Color.white.opacity(0.74))
                        }
                    }
                }

                HStack(spacing: 6) {
                    Image(systemName: "play.fill")
                    Text(duration)
                    Spacer(minLength: 0)
                    Image(systemName: "waveform")
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.white.opacity(0.8))
            }
            .foregroundStyle(.white)
            .padding(compact ? 13 : FiveQSpacing.medium)
        }
        .background {
            // Only the right edge of the back card is visible behind Chris.
            Image(photo)
                .resizable()
                .scaledToFill()
                .scaleEffect(compact ? 1.5 : 1)
                .offset(x: compact ? 46 : 0, y: compact ? 24 : 0)
        }
        .clipShape(.rect(cornerRadius: compact ? FiveQRadius.large : 28))
        .overlay {
            RoundedRectangle(
                cornerRadius: compact ? FiveQRadius.large : 28,
                style: .continuous
            )
            .stroke(Color.white.opacity(0.23), lineWidth: 1)
        }
        .shadow(color: Color.black.opacity(0.2), radius: 20, y: 12)
    }
}

private struct WelcomeQuestionBubble: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: FiveQSpacing.small) {
                FiveQAvatar(imageURL: nil, name: "Jackson", size: 34)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Jackson asked")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(FiveQColor.ink)
                }

                Spacer(minLength: 0)

                Image(systemName: "questionmark.bubble.fill")
                    .font(.subheadline)
                    .foregroundStyle(FiveQColor.action)
                    .accessibilityHidden(true)
            }
            Text("“What made you smile today?”")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(FiveQColor.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 166, alignment: .leading)
        .background(
            FiveQColor.surface.opacity(0.96),
            in: .rect(cornerRadius: FiveQRadius.large)
        )
        .overlay {
            RoundedRectangle(cornerRadius: FiveQRadius.large, style: .continuous)
                .stroke(FiveQColor.divider, lineWidth: 1)
        }
        .shadow(color: Color.black.opacity(0.11), radius: 16, y: 8)
    }
}

#Preview {
    WelcomeView {}
}
