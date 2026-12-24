import FiveQDesign
import SwiftUI

@MainActor
struct PublishingStrip: View {
    let model: CreatorModel
    @Environment(\.dynamicTypeSize) private var typeSize

    private var publisher: PublishCoordinator { model.publisher }

    var body: some View {
        if publisher.stage != nil || publisher.message != nil {
            VStack(alignment: .leading, spacing: 6) {
                if let stage = publisher.stage {
                    let layout = typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                        : AnyLayout(HStackLayout(spacing: 12))
                    layout {
                        status(stage)
                        actions(stage)
                    }
                }
                if let message = publisher.message {
                    Label {
                        Text(message).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    .font(.footnote)
                    .accessibilityIdentifier("creator.publish.message")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: 420, alignment: .leading)
            .foregroundStyle(FiveQColor.ink)
            .buttonStyle(.plain)
            .background(FiveQColor.surface, in: .rect(cornerRadius: 16))
            .overlay {
                RoundedRectangle(cornerRadius: 16).strokeBorder(FiveQColor.divider)
                    .allowsHitTesting(false)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Publishing")
        }
    }

    private func status(_ stage: PublishJobStage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if stage == .succeeded {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(FiveQColor.success)
                } else if stage == .failed && publisher.message == nil {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                Text(stage.displayName)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Text(publisher.progressFraction, format: .percent.precision(.fractionLength(0)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(FiveQColor.secondary)
                    .fixedSize()
            }
            if stage != .succeeded && stage != .canceled && stage != .failed {
                ProgressView(value: publisher.progressFraction)
                    .progressViewStyle(.linear)
                    .tint(FiveQColor.action)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("creator.publish.progress")
    }

    @ViewBuilder private func actions(_ stage: PublishJobStage) -> some View {
        if let job = publisher.currentJob {
            if publisher.activeJobID != nil || stage.isTransferring {
                Button(role: .destructive) {
                    if publisher.activeJobID != nil {
                        publisher.cancel()
                    } else {
                        publisher.cancel(job: job)
                    }
                } label: {
                    actionLabel("Cancel", tint: FiveQColor.danger)
                }
                .accessibilityIdentifier("creator.publish.cancel")
            } else if publisher.canRetry {
                Button { publisher.retry(job: job) } label: {
                    actionLabel("Retry", tint: FiveQColor.action)
                }
                .accessibilityIdentifier("creator.publish.retry")
            }
        }
    }

    private func actionLabel(_ title: LocalizedStringKey, tint: Color) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(tint)
            .fixedSize()
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(tint.opacity(0.15), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(.rect)
    }
}
