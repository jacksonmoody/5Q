import FiveQDesign
import FiveQDomain
import SwiftUI

enum CardTool: String, CaseIterable {
    case background, font, alignment, entrance, duration, transition

    var label: String { self == .entrance ? "Animation" : rawValue.capitalized }

    func label(isLast: Bool) -> String {
        self == .transition && isLast ? "Ending" : label
    }

    var symbol: String {
        switch self {
        case .background: "paintpalette"
        case .font: "textformat"
        case .alignment: "text.alignleft"
        case .entrance: "arrow.up.to.line"
        case .duration: "timer"
        case .transition: "rectangle.2.swap"
        }
    }
}

struct CardEditingTools: View {
    @Binding var chapter: EditChapter
    let chapterLimit: Int
    let isLast: Bool
    let tool: CardTool

    var body: some View {
        VStack(spacing: 0) {
            optionStrip {
                switch tool {
                case .background: backgrounds
                case .font: fonts
                case .alignment: alignments
                case .entrance: entrances
                case .duration: duration
                case .transition: transitions
                }
            }
            if tool == .transition, chapter.transition != .cut {
                transitionSettings
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(FiveQColor.ink)
        .tint(FiveQColor.action)
        .id(tool)
    }

    private func optionStrip<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8, content: content)
                .padding(.horizontal, 12)
                .frame(height: 60)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .defaultScrollAnchor(.center, for: .alignment)
        .frame(height: 60)
    }

    @ViewBuilder private var backgrounds: some View {
        option("Dark", "creator.theme.dark", selected: chapter.theme == .dark,
               swatch: Color(red: 0.047, green: 0.094, blue: 0.125)) {
            chapter.theme = .dark
        }
        option("Light", "creator.theme.light", selected: chapter.theme == .light,
               swatch: Color(red: 0.965, green: 0.98, blue: 0.988)) {
            chapter.theme = .light
        }
        option("Custom", "creator.theme.accent", selected: chapter.theme == .accent,
               swatch: chapter.resolvedTitleColor.color) {
            chapter.theme = .accent
        }
        EditorColorOptions($chapter.cardColor, selected: chapter.theme == .accent ? chapter.resolvedTitleColor : nil,
               label: "Card color", id: "creator.title.color")
    }

    @ViewBuilder private var fonts: some View {
        ForEach(TitleCardFont.allCases, id: \.self) { font in
            let face = switch font {
            case .classic: "AvenirNext-Bold"
            case .rounded: "ArialRoundedMTBold"
            case .serif: "Georgia-Bold"
            case .mono: "Menlo-Bold"
            }
            option(font.rawValue.capitalized, "creator.title.font.\(font.rawValue)",
                   selected: (chapter.titleFont ?? .classic) == font,
                   font: .custom(face, size: 17, relativeTo: .headline)) {
                chapter.titleFont = font
            }
        }
    }

    @ViewBuilder private var alignments: some View {
        ForEach(TitleCardAlignment.allCases, id: \.self) { alignment in
            option(alignment.rawValue.capitalized, "creator.title.alignment.\(alignment.rawValue)",
                   selected: (chapter.titleAlignment ?? .center) == alignment,
                   symbol: alignment == .center ? "text.aligncenter" : "text.alignleft") {
                chapter.titleAlignment = alignment
            }
        }
    }

    @ViewBuilder private var entrances: some View {
        ForEach(TitleCardEntrance.allCases, id: \.self) { entrance in
            let icon: String? = switch entrance {
            case .still: "rectangle"
            case .fade: nil
            case .slide: "arrow.up"
            }
            option(entrance == .fade ? "Fade In & Out" : entrance.rawValue.capitalized,
                   "creator.title.entrance.\(entrance.rawValue)",
                   selected: (chapter.titleEntrance ?? .still) == entrance, symbol: icon) {
                chapter.titleEntrance = entrance
            }
        }
    }

    private var availableTime: Int {
        // Let an older draft shrink one step at a time until it fits.
        max(chapterLimit, chapter.totalDurationMilliseconds) - (chapter.clip?.durationMilliseconds ?? 0)
    }

    @ViewBuilder private var duration: some View {
        let maximum = min(FiveQLimits.maximumTitleCardDurationMilliseconds,
                          availableTime - chapter.transitionDurationMilliseconds)
        durationControl(
            $chapter.titleCardDurationMilliseconds, forTransition: false,
            minimum: FiveQLimits.minimumTitleCardDurationMilliseconds, maximum: maximum
        )
        if chapter.titleCardDurationMilliseconds + 100 > maximum && maximum < FiveQLimits.maximumTitleCardDurationMilliseconds {
            timeLimitHint("Trim the answer for more time")
        }
    }

    private var transitionLimit: Int {
        let remaining = max(0, availableTime - chapter.titleCardDurationMilliseconds)
        let step = FiveQLimits.transitionDurationStepMilliseconds
        return min(FiveQLimits.maximumTransitionDurationMilliseconds, remaining / step * step)
    }

    private var transitionSettings: some View {
        HStack(spacing: 6) {
            if chapter.transition != .colorDip {
                Text("Duration")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(FiveQColor.secondary)
                    .lineLimit(1)
            }
            durationControl(
                $chapter.transitionDurationMilliseconds, forTransition: true,
                minimum: FiveQLimits.minimumTransitionDurationMilliseconds, maximum: transitionLimit
            )
            if chapter.transition == .colorDip {
                Divider().frame(height: 28)
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        EditorColorOptions($chapter.dipColor, selected: chapter.transitionAccentColor,
                               label: isLast ? "Ending color" : "Transition color", id: "creator.transition.color")
                    }
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
        .frame(height: 56)
    }

    private func durationControl(
        _ time: Binding<Int>, forTransition: Bool, minimum: Int, maximum: Int
    ) -> some View {
        let value = time.wrappedValue
        let seconds = Double(value) / 1_000
        let step = forTransition ? FiveQLimits.transitionDurationStepMilliseconds : 100
        let name = forTransition ? "transition" : "title"
        let id = "creator.\(name).duration"
        func adjust(_ increase: Bool) -> some View {
            let next = value + (increase ? step : -step)
            let enabled = next >= minimum && next <= maximum
            return Button {
                time.wrappedValue = next
            } label: {
                Image(systemName: increase ? "plus" : "minus")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(FiveQColor.action)
                    .frame(width: 34, height: 34)
                    .background(FiveQColor.wash, in: .circle)
                    .frame(width: 44, height: 44).contentShape(.rect)
            }
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.4)
            .accessibilityLabel("\(increase ? "Increase" : "Decrease") \(name) duration")
            .accessibilityIdentifier(id + (increase ? ".plus" : ".minus"))
        }
        return HStack(spacing: 0) {
            adjust(false)
            Text("\(seconds, format: .number.precision(.fractionLength(1))) s")
                .font(.headline.monospacedDigit())
                .lineLimit(1).minimumScaleFactor(0.7)
                .frame(width: forTransition ? 58 : 76)
                .accessibilityLabel(forTransition ? "Transition duration" : "Title duration")
                .accessibilityValue("\(seconds, format: .number.precision(.fractionLength(1))) seconds")
                .accessibilityIdentifier(id)
            adjust(true)
        }
    }

    @ViewBuilder private var transitions: some View {
        ForEach(ChapterTransition.allCases, id: \.self) { transition in
            let title = switch transition {
            case .cut: "Cut"
            case .crossfade: isLast ? "Fade to Black" : "Crossfade"
            case .colorDip: isLast ? "Fade to Color" : "Color Dip"
            }
            let enabled = transition == .cut || transitionLimit >= FiveQLimits.minimumTransitionDurationMilliseconds
            option(title, "creator.transition.\(transition.rawValue)",
                   selected: chapter.transition == transition,
                   swatch: transition == .colorDip ? chapter.transitionAccentColor.color : nil) {
                var change = chapter
                change.transition = transition
                change.transitionDurationMilliseconds = min(change.transitionDurationMilliseconds, transitionLimit)
                chapter = change
            }
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.4)
        }
        if transitionLimit < FiveQLimits.minimumTransitionDurationMilliseconds {
            timeLimitHint("Trim the answer or shorten the title")
        }
    }

    private func timeLimitHint(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(FiveQColor.secondary)
            .frame(maxWidth: 144, alignment: .leading)
            .lineLimit(2)
    }

    private func option(
        _ title: String, _ identifier: String, selected: Bool, symbol: String? = nil,
        swatch: Color? = nil, font: Font = .subheadline.weight(.semibold), action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let swatch {
                    Circle().fill(swatch)
                        .overlay { Circle().strokeBorder(FiveQColor.ink.opacity(0.18)) }
                        .frame(width: 18, height: 18)
                } else if let symbol {
                    Image(systemName: symbol).foregroundStyle(selected ? FiveQColor.action : FiveQColor.ink)
                }
                Text(title).font(font).lineLimit(1).minimumScaleFactor(0.7)
                    .foregroundStyle(selected ? FiveQColor.action : FiveQColor.ink)
            }
            .padding(.horizontal, tool == .transition ? 9 : 12)
            .frame(minWidth: 46, minHeight: 46, maxHeight: 46)
            .background(selected ? FiveQColor.wash : FiveQColor.canvas,
                        in: .rect(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(selected ? FiveQColor.action : FiveQColor.divider, lineWidth: 1.5)
            }
            .contentShape(.rect)
        }
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

}

struct EditorColorOptions: View {
    let binding: Binding<Color>
    let selected: TransitionAccentColor?
    let label: String
    let id: String
    let includeNeutrals: Bool

    init(_ binding: Binding<Color>, selected: TransitionAccentColor?, label: String, id: String, includeNeutrals: Bool = false) {
        self.binding = binding
        self.selected = selected
        self.label = label
        self.id = id
        self.includeNeutrals = includeNeutrals
    }

    var body: some View {
        ColorPicker(label, selection: binding, supportsOpacity: false)
            .labelsHidden()
            .frame(width: 44, height: 46)
            .accessibilityLabel(label)
            .accessibilityIdentifier(id)
        ForEach(includeNeutrals ? Self.neutrals + Self.swatches : Self.swatches, id: \.name) { swatch in
            let active = selected == swatch.color
            Button {
                binding.wrappedValue = swatch.color.color
            } label: {
                Circle()
                    .fill(swatch.color.color)
                    .frame(width: 32, height: 32)
                    .overlay { Circle().strokeBorder(FiveQColor.ink.opacity(0.15)) }
                    .overlay {
                        if active {
                            Image(systemName: "checkmark")
                                .font(.subheadline.bold())
                                .foregroundStyle(swatch.color.usesDarkForeground ? Color.black : .white)
                        }
                    }
                    .frame(width: 40, height: 40)
                    .overlay { Circle().strokeBorder(active ? FiveQColor.action : .clear, lineWidth: 2) }
                    .frame(width: 44, height: 46)
                    .contentShape(.rect)
            }
            .accessibilityLabel(swatch.name)
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier("\(id).\(swatch.name.lowercased())")
        }
    }

    private static let neutrals: [(name: String, color: TransitionAccentColor)] = [
        ("Black", .black),
        ("White", .init(red: 255, green: 255, blue: 255))
    ]

    private static let swatches: [(name: String, color: TransitionAccentColor)] = [
        ("Ocean", .fiveQBlue),
        ("Lagoon", .init(red: 8, green: 111, blue: 111)),
        ("Mint", .init(red: 146, green: 233, blue: 203)),
        ("Apricot", .init(red: 255, green: 185, blue: 126)),
        ("Berry", .init(red: 164, green: 43, blue: 86)),
        ("Iris", .init(red: 97, green: 72, blue: 192))
    ]
}

private extension EditChapter {
    var cardColor: Color {
        get { resolvedTitleColor.color }
        set {
            theme = .accent
            titleColor = TransitionAccentColor(newValue)
        }
    }

    var dipColor: Color {
        get { transitionAccentColor.color }
        set {
            // Old drafts use the transition accent as the title's initial color.
            titleColor = resolvedTitleColor
            transitionAccentColor = TransitionAccentColor(newValue)
        }
    }
}

extension TransitionAccentColor {
    var color: Color {
        Color(.sRGB, red: redComponent, green: greenComponent, blue: blueComponent)
    }

    init(_ color: Color) {
        let resolved = color.resolve(in: EnvironmentValues())
        func byte(_ component: Float) -> UInt8 {
            UInt8(clamping: Int((component * 255).rounded()))
        }
        self.init(red: byte(resolved.red), green: byte(resolved.green), blue: byte(resolved.blue))
    }
}
