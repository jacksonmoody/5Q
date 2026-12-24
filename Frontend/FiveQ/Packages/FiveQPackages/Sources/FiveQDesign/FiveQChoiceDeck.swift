import SwiftUI

public struct FiveQChoice<Value: Hashable>: Identifiable {
    public let value: Value
    public let title: String
    public let detail: String?
    public let systemImage: String
    public let accessibilityIdentifier: String?

    public var id: Value { value }

    public init(
        value: Value,
        title: String,
        detail: String? = nil,
        systemImage: String,
        accessibilityIdentifier: String? = nil
    ) {
        self.value = value
        self.title = title
        self.detail = detail
        self.systemImage = systemImage
        self.accessibilityIdentifier = accessibilityIdentifier
    }
}

public struct FiveQChoiceDeck<Value: Hashable>: View {
    private let label: String
    @Binding private var selection: Value
    private let choices: [FiveQChoice<Value>]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public init(
        _ label: String,
        selection: Binding<Value>,
        choices: [FiveQChoice<Value>]
    ) {
        self.label = label
        _selection = selection
        self.choices = choices
    }

    public var body: some View {
        choiceLayout {
            ForEach(choices) { choice in
                choiceButton(choice)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    private var choiceLayout: AnyLayout {
        if dynamicTypeSize.isAccessibilitySize {
            AnyLayout(VStackLayout(spacing: FiveQSpacing.small))
        } else {
            AnyLayout(HStackLayout(spacing: FiveQSpacing.small))
        }
    }

    private func choiceButton(_ choice: FiveQChoice<Value>) -> some View {
        let isSelected = selection == choice.value

        return Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                selection = choice.value
            }
        } label: {
            Group {
                if let detail = choice.detail {
                    regularLabel(
                        title: choice.title,
                        detail: detail,
                        systemImage: choice.systemImage,
                        isSelected: isSelected
                    )
                } else {
                    compactLabel(
                        title: choice.title,
                        systemImage: choice.systemImage,
                        isSelected: isSelected
                    )
                }
            }
            .frame(maxWidth: .infinity)
            .background(
                isSelected ? FiveQColor.wash : FiveQColor.surface,
                in: .rect(cornerRadius: FiveQRadius.medium)
            )
            .overlay {
                RoundedRectangle(cornerRadius: FiveQRadius.medium, style: .continuous)
                    .stroke(
                        isSelected ? FiveQColor.action : FiveQColor.divider,
                        lineWidth: isSelected ? 2 : 1
                    )
            }
            .shadow(
                color: isSelected ? FiveQColor.action.opacity(0.14) : .clear,
                radius: 10,
                y: 5
            )
            .contentShape(RoundedRectangle(cornerRadius: FiveQRadius.medium, style: .continuous))
        }
        .buttonStyle(FiveQChoiceDeckButtonStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(choice.title)
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityHint(choice.detail ?? "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(choice.accessibilityIdentifier ?? choice.title)
    }

    private func regularLabel(
        title: String,
        detail: String,
        systemImage: String,
        isSelected: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: FiveQSpacing.medium) {
            HStack {
                choiceIcon(systemImage, isSelected: isSelected)

                Spacer(minLength: FiveQSpacing.small)

                Image(systemName: "checkmark.circle.fill")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(FiveQColor.action)
                    .opacity(isSelected ? 1 : 0)
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(isSelected ? FiveQColor.actionPressed : FiveQColor.ink)

                Text(detail)
                    .font(.caption)
                    .foregroundStyle(FiveQColor.secondary)
            }
        }
        .padding(FiveQSpacing.medium)
        .frame(minHeight: 112, alignment: .leading)
    }

    private func compactLabel(
        title: String,
        systemImage: String,
        isSelected: Bool
    ) -> some View {
        VStack(spacing: 7) {
            choiceIcon(systemImage, isSelected: isSelected)

            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isSelected ? FiveQColor.actionPressed : FiveQColor.ink)

            Capsule()
                .fill(isSelected ? FiveQColor.action : Color.clear)
                .frame(width: 22, height: 4)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, FiveQSpacing.small)
        .padding(.vertical, 10)
        .frame(minHeight: 82)
    }

    private func choiceIcon(_ systemImage: String, isSelected: Bool) -> some View {
        Image(systemName: systemImage)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isSelected ? FiveQColor.onAction : FiveQColor.action)
            .frame(width: 34, height: 34)
            .background(isSelected ? FiveQColor.action : FiveQColor.wash, in: .circle)
            .overlay {
                Circle()
                    .stroke(isSelected ? Color.clear : FiveQColor.divider, lineWidth: 1)
            }
            .accessibilityHidden(true)
    }
}

private struct FiveQChoiceDeckButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.86 : 1)
    }
}
