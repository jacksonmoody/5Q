import Foundation
import SwiftUI

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public enum FiveQColor {
    public static let canvas = adaptiveColor(
        light: RGB(0xF6, 0xFA, 0xFC),
        dark: RGB(0x0C, 0x17, 0x1F)
    )

    public static let surface = adaptiveColor(
        light: RGB(0xFF, 0xFF, 0xFF),
        dark: RGB(0x12, 0x23, 0x2E)
    )

    public static let action = adaptiveColor(
        light: RGB(0x28, 0x6F, 0xA9),
        dark: RGB(0x65, 0xAD, 0xE0)
    )

    // The filled action color gets lighter in Dark Mode.
    public static let onAction = adaptiveColor(
        light: RGB(0xFF, 0xFF, 0xFF),
        dark: RGB(0x0C, 0x17, 0x1F)
    )

    public static let actionPressed = adaptiveColor(
        light: RGB(0x1F, 0x62, 0x8F),
        dark: RGB(0x52, 0xA2, 0xDA)
    )

    public static let pressed = actionPressed

    public static let wash = adaptiveColor(
        light: RGB(0xE5, 0xF2, 0xFA),
        dark: RGB(0x19, 0x34, 0x46)
    )

    public static let divider = adaptiveColor(
        light: RGB(0xD9, 0xE6, 0xEE),
        dark: RGB(0x2C, 0x4A, 0x5B)
    )

    public static let ink = adaptiveColor(
        light: RGB(0x14, 0x21, 0x2B),
        dark: RGB(0xEE, 0xF7, 0xFB)
    )

    public static let secondary = adaptiveColor(
        light: RGB(0x5B, 0x6E, 0x7E),
        dark: RGB(0xA8, 0xBB, 0xC7)
    )

    public static let success = adaptiveColor(
        light: RGB(0x2C, 0x78, 0x56),
        dark: RGB(0x69, 0xC5, 0x96)
    )

    public static let danger = adaptiveColor(
        light: RGB(0xB5, 0x3A, 0x45),
        dark: RGB(0xF0, 0x7F, 0x88)
    )
}

public enum FiveQSpacing {
    public static let xSmall: CGFloat = 4
    public static let small: CGFloat = 8
    public static let medium: CGFloat = 16
    public static let large: CGFloat = 24
    public static let xLarge: CGFloat = 32
    public static let xxLarge: CGFloat = 48
}

public enum FiveQRadius {
    public static let small: CGFloat = 10
    public static let medium: CGFloat = 16
    public static let large: CGFloat = 22
}

public struct FiveQBrandMark: View {
    private let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    public init(size: CGFloat = 44) {
        self.size = size
    }

    public var body: some View {
        Image("logo")
            .renderingMode(colorScheme == .dark ? .template : .original)
            .resizable()
            .scaledToFit()
            .foregroundStyle(FiveQColor.action)
            .frame(width: size * 792 / 490, height: size)
    }
}

public struct FiveQAvatar: View {
    private let imageURL: URL?
    private let name: String
    private let size: CGFloat
    private let placeholderColor: Color?

    public init(imageURL: URL?, name: String, size: CGFloat, placeholderColor: Color? = nil) {
        self.imageURL = imageURL
        self.name = name
        self.size = size
        self.placeholderColor = placeholderColor
    }

    private var placeholderBackground: Color {
        placeholderColor?.opacity(0.07) ?? FiveQColor.wash
    }

    public var body: some View {
        Group {
            if let imageURL {
                AsyncImage(url: imageURL, transaction: .init(animation: .easeOut(duration: 0.2))) { phase in
                    switch phase {
                    case let .success(image):
                        image
                            .resizable()
                            .scaledToFill()
                    case .empty:
                        ProgressView()
                            .controlSize(size < 40 ? .mini : .small)
                            .tint(placeholderColor ?? FiveQColor.action)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(placeholderBackground)
                    case .failure:
                        fallback
                    @unknown default:
                        fallback
                    }
                }
            } else {
                fallback
            }
        }
        .frame(width: size, height: size)
        .clipShape(.circle)
        .overlay {
            Circle()
                .stroke(FiveQColor.divider, lineWidth: 1)
        }
        .accessibilityLabel(name.isEmpty ? "Profile" : name)
    }

    private var fallback: some View {
        ZStack {
            placeholderBackground

            Text(initials)
                .font(.system(size: size * 0.34, weight: .semibold, design: .rounded))
                .foregroundStyle(placeholderColor ?? FiveQColor.actionPressed)
                .minimumScaleFactor(0.6)
        }
    }

    private var initials: String {
        let parts = name
            .split(whereSeparator: \Character.isWhitespace)
            .prefix(2)
        let value = parts.compactMap(\.first).map(String.init).joined()
        return value.isEmpty ? "5Q" : value.uppercased()
    }
}

public struct FiveQStatusBadge: View {
    private let text: String
    private let tint: Color

    public init(text: String, tint: Color = FiveQColor.action) {
        self.text = text
        self.tint = tint
    }

    public var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, FiveQSpacing.small)
            .padding(.vertical, FiveQSpacing.xSmall + 1)
            .background(tint.opacity(0.11), in: .capsule)
            .overlay {
                Capsule()
                    .stroke(tint.opacity(0.2), lineWidth: 1)
            }
            .accessibilityAddTraits(.isStaticText)
    }
}

public struct FiveQInlineNotice: View {
    private let message: String
    private let systemImage: String
    private let tint: Color

    public init(
        message: String,
        systemImage: String = "info.circle.fill",
        tint: Color = FiveQColor.action
    ) {
        self.message = message
        self.systemImage = systemImage
        self.tint = tint
    }

    public var body: some View {
        HStack(alignment: .top, spacing: FiveQSpacing.small) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)

            Text(message)
                .font(.subheadline)
                .foregroundStyle(FiveQColor.ink)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(FiveQSpacing.medium)
        .background(tint.opacity(0.08), in: .rect(cornerRadius: FiveQRadius.medium))
        .overlay {
            RoundedRectangle(cornerRadius: FiveQRadius.medium, style: .continuous)
                .stroke(tint.opacity(0.18), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }
}

public struct FiveQEmptyStateView: View {
    private let title: String
    private let message: AttributedString
    private let systemImage: String
    private let messageContainsLink: Bool

    public init(title: String, message: String, systemImage: String) {
        self.title = title
        self.message = AttributedString(message)
        self.systemImage = systemImage
        messageContainsLink = false
    }

    public init(title: String, message: AttributedString, systemImage: String) {
        self.title = title
        self.message = message
        self.systemImage = systemImage
        messageContainsLink = true
    }

    public var body: some View {
        VStack(spacing: FiveQSpacing.medium) {
            Image(systemName: systemImage)
                .font(.system(size: 25, weight: .medium))
                .foregroundStyle(FiveQColor.action)
                .frame(width: 56, height: 56)
                .background(FiveQColor.wash, in: .circle)
                .overlay {
                    Circle()
                        .stroke(FiveQColor.divider, lineWidth: 1)
                }
                .accessibilityHidden(true)

            VStack(spacing: FiveQSpacing.small) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(FiveQColor.ink)

                if !message.characters.isEmpty {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(FiveQColor.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: 360)
        .padding(FiveQSpacing.large)
        .accessibilityElement(children: messageContainsLink ? .contain : .combine)
    }
}

/// Short requests finish without drawing a spinner. Removing the view cancels the delay.
public struct FiveQDelayedProgress: View {
    private let label: String
    @State private var isVisible = false

    public init(_ label: String) {
        self.label = label
    }

    public var body: some View {
        ZStack {
            if isVisible {
                ProgressView().accessibilityLabel(label)
            }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            isVisible = true
        }
        .onDisappear { isVisible = false }
    }
}

public struct FiveQLoadingView: View {
    private let message: String

    public init(message: String = "Loading…") {
        self.message = message
    }

    public var body: some View {
        VStack(spacing: FiveQSpacing.medium) {
            FiveQBrandMark(size: 52)

            ProgressView()
                .controlSize(.regular)
                .tint(FiveQColor.action)

            Text(message)
                .font(.subheadline)
                .foregroundStyle(FiveQColor.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FiveQColor.canvas)
        .accessibilityElement(children: .combine)
    }
}

public struct FiveQSectionHeader: View {
    private let title: String
    private let message: String?

    public init(_ title: String, message: String? = nil) {
        self.title = title
        self.message = message
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
            Text(title)
                .font(.headline)
                .foregroundStyle(FiveQColor.ink)

            if let message {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(FiveQColor.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textCase(nil)
        .accessibilityElement(children: .combine)
    }
}

public extension View {
    func fiveQScreenBackground() -> some View {
        scrollContentBackground(.hidden)
            .background(FiveQColor.canvas.ignoresSafeArea())
            .tint(FiveQColor.action)
    }

    func fiveQListRow(emphasis: Bool = false) -> some View {
        listRowBackground(emphasis ? FiveQColor.wash : FiveQColor.surface)
            .listRowSeparatorTint(FiveQColor.divider)
    }

    func fiveQCard(emphasis: Bool = false) -> some View {
        padding(FiveQSpacing.medium)
            .background(
                emphasis ? FiveQColor.wash : FiveQColor.surface,
                in: .rect(cornerRadius: FiveQRadius.large)
            )
            .overlay {
                RoundedRectangle(cornerRadius: FiveQRadius.large, style: .continuous)
                    .stroke(FiveQColor.divider, lineWidth: 1)
            }
    }

    func fiveQInputField() -> some View {
        padding(.horizontal, 14)
            .frame(minHeight: 50)
            .background(FiveQColor.canvas, in: .rect(cornerRadius: FiveQRadius.small))
            .overlay {
                RoundedRectangle(cornerRadius: FiveQRadius.small, style: .continuous)
                    .stroke(FiveQColor.divider, lineWidth: 1)
            }
    }

    @ViewBuilder
    func fiveQGlassSurface(
        cornerRadius: CGFloat = FiveQRadius.large,
        interactive: Bool = false
    ) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            if interactive {
                glassEffect(
                    .regular.interactive(),
                    in: .rect(cornerRadius: cornerRadius)
                )
            } else {
                glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
            }
        } else {
            background(.ultraThinMaterial, in: .rect(cornerRadius: cornerRadius))
        }
        #else
        background(.ultraThinMaterial, in: .rect(cornerRadius: cornerRadius))
        #endif
    }

    @ViewBuilder
    func fiveQPrimaryAction() -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            foregroundStyle(FiveQColor.onAction)
                .buttonStyle(.glassProminent)
                .tint(FiveQColor.action)
                .controlSize(.large)
                .fontWeight(.semibold)
        } else {
            foregroundStyle(FiveQColor.onAction)
                .buttonStyle(.borderedProminent)
                .tint(FiveQColor.action)
                .controlSize(.large)
                .fontWeight(.semibold)
        }
        #else
        foregroundStyle(FiveQColor.onAction)
            .buttonStyle(.borderedProminent)
            .tint(FiveQColor.action)
            .controlSize(.large)
            .fontWeight(.semibold)
        #endif
    }

    func fiveQSecondaryAction() -> some View {
        buttonStyle(.bordered)
            .tint(FiveQColor.action)
            .controlSize(.large)
            .fontWeight(.semibold)
    }

    func fiveQDestructiveAction() -> some View {
        buttonStyle(.bordered)
            .tint(FiveQColor.danger)
            .controlSize(.large)
            .fontWeight(.semibold)
    }
}

private struct RGB: Sendable {
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat

    init(_ red: Int, _ green: Int, _ blue: Int) {
        self.red = CGFloat(red) / 255
        self.green = CGFloat(green) / 255
        self.blue = CGFloat(blue) / 255
    }
}

private func adaptiveColor(light: RGB, dark: RGB) -> Color {
    #if canImport(UIKit)
    Color(
        uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
        }
    )
    #elseif canImport(AppKit)
    Color(
        nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.darkAqua, .aqua])
            let rgb = match == .darkAqua ? dark : light
            return NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
        }
    )
    #else
    Color(red: light.red, green: light.green, blue: light.blue)
    #endif
}
