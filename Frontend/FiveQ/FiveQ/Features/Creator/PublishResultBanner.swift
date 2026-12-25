import FiveQDesign
import SwiftUI

struct PublishResultBanner: View {
    let succeeded: Bool
    let retry: (() -> Void)?
    let dismiss: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: FiveQSpacing.small) {
                status.fixedSize()
                Spacer(minLength: 0)
                actions
            }
            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                status
                actions.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .buttonStyle(.plain)
        .padding(.leading, FiveQSpacing.medium)
        .padding([.vertical, .trailing], FiveQSpacing.small)
        .frame(maxWidth: 420)
        .background(FiveQColor.surface, in: .rect(cornerRadius: FiveQRadius.medium))
        .overlay {
            RoundedRectangle(cornerRadius: FiveQRadius.medium)
                .strokeBorder(FiveQColor.divider)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("publish.result")
    }

    private var status: some View {
        HStack(spacing: FiveQSpacing.small) {
            Image(systemName: succeeded ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.title3)
                .foregroundStyle(succeeded ? FiveQColor.success : FiveQColor.danger)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
                Text(succeeded ? "Video published" : "Couldn’t publish video")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(FiveQColor.ink)
                if !succeeded {
                    Text("Your draft is saved.")
                        .font(.footnote)
                        .foregroundStyle(FiveQColor.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var actions: some View {
        HStack(spacing: FiveQSpacing.xSmall) {
            if let retry {
                Button(action: retry) {
                    Text("Retry")
                        .foregroundStyle(FiveQColor.action)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(FiveQColor.wash, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                }
                .accessibilityIdentifier("publish.retry")
            }
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .foregroundStyle(FiveQColor.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel("Dismiss")
            .accessibilityIdentifier("publish.dismiss")
        }
        .font(.subheadline.weight(.semibold))
    }
}

@MainActor
struct PublishNotifications: View {
    let dependencies: AppDependencies
    @Environment(\.scenePhase) private var phase

    private var updates: PublicationUpdates { dependencies.persistence.publications }

    var body: some View {
        if let result = updates.results.first, phase == .active {
            PublishResultBanner(
                succeeded: result.succeeded,
                retry: retryAction(for: result),
                dismiss: { updates.dismiss(result) }
            )
            .padding(.horizontal, FiveQSpacing.medium)
            .padding(.top, FiveQSpacing.small)
            .id(result.id)
            .task(id: result.id) {
                do {
                    try await Task.sleep(for: .seconds(result.succeeded ? 6 : 12))
                    updates.dismiss(result)
                } catch { }
            }
        }
    }

    private func retryAction(for result: PublicationUpdates.Result) -> (() -> Void)? {
        guard !result.succeeded,
              let job = try? dependencies.persistence.publishJobs().first(where: { $0.id == result.jobID }),
              (try? dependencies.persistence.canRetry(job)) == true else { return nil }
        return {
            guard let current = try? dependencies.persistence.publishJobs().first(where: { $0.id == result.jobID }) else {
                updates.dismiss(result)
                return
            }
            let publisher = PublishCoordinator(dependencies: dependencies, job: current)
            publisher.retry(job: current)
        }
    }
}
