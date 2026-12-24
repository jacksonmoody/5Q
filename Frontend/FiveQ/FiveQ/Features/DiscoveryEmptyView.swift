import FiveQDesign
import SwiftUI

struct DiscoveryEmptyView<Identity: View, Action: View>: View {
    let title: String
    let message: String
    @ViewBuilder let identity: () -> Identity
    @ViewBuilder let action: () -> Action

    var body: some View {
        GeometryReader { space in
            let wide = space.size.width >= 640 && space.size.width > space.size.height
            let layout = wide
                ? AnyLayout(HStackLayout(spacing: FiveQSpacing.xxLarge))
                : AnyLayout(VStackLayout(spacing: FiveQSpacing.xLarge))
            ScrollView {
                layout {
                    identity()
                        .frame(maxWidth: wide ? 220 : 324)
                    VStack(spacing: FiveQSpacing.large) {
                        VStack(spacing: FiveQSpacing.small) {
                            Text(title)
                                .font(.title.bold())
                                .foregroundStyle(FiveQColor.ink)
                                .accessibilityAddTraits(.isHeader)
                            Text(message)
                                .foregroundStyle(FiveQColor.secondary)
                                .frame(maxWidth: 282)
                        }
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        action()
                            .fiveQPrimaryAction()
                    }
                    .frame(maxWidth: 324)
                }
                .padding(FiveQSpacing.large)
                .frame(maxWidth: .infinity, minHeight: space.size.height)
            }
            .scrollIndicators(.hidden)
        }
        .fiveQScreenBackground()
    }
}
