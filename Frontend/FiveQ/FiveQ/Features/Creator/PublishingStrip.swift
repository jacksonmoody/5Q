import FiveQDesign
import FiveQDomain
import SwiftUI

@MainActor
struct PublishingStrip: View {
    let publisher: PublishCoordinator
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cover: CGImage?
    @State private var confirmingCancellation = false

    var body: some View {
        if publisher.stage != nil || publisher.message != nil {
            VStack(alignment: .leading, spacing: 6) {
                if let stage = publisher.stage {
                    let layout = typeSize.isAccessibilitySize && !stage.isTransferring && publisher.activeJobID == nil
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                        : AnyLayout(HStackLayout(spacing: 12))
                    layout {
                        if !typeSize.isAccessibilitySize {
                            thumbnail
                        }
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
                    .padding(.trailing, 7)
                    .accessibilityIdentifier("creator.publish.message")
                }
            }
            .padding(.vertical, 10)
            .padding(.leading, 12)
            .padding(.trailing, 5)
            .frame(maxWidth: 420, alignment: .leading)
            .foregroundStyle(FiveQColor.ink)
            .buttonStyle(.plain)
            .background(FiveQColor.surface, in: .rect(cornerRadius: 20))
            .overlay {
                RoundedRectangle(cornerRadius: 20)
                    .strokeBorder(FiveQColor.divider.opacity(0.7))
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.045), radius: 7, y: 2)
            .padding(.bottom, FiveQSpacing.small)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Publishing")
        }
    }

    private var thumbnail: some View {
        FiveQColor.wash
            .frame(width: 34, height: 48)
            .overlay {
                if let cover {
                    Image(decorative: cover, scale: 1).resizable().scaledToFill()
                } else {
                    Image(systemName: "video.fill").foregroundStyle(FiveQColor.action)
                }
            }
            .clipShape(.rect(cornerRadius: 7))
            .accessibilityHidden(true)
            .task(id: publisher.currentJob?.id) {
                cover = nil
                let store = publisher.persistence
                guard let job = publisher.currentJob,
                      let chapter = try? store.recipe(id: job.recipeID)?.chapters.first,
                      let clip = chapter.clip,
                      (0 ..< clip.durationMilliseconds).contains(chapter.coverFrameMilliseconds)
                else { return }
                // Use the selected frame and edits, even before the export exists.
                let frames = await EditorFrames.images(
                    clip: clip, root: store.mediaRoot,
                    at: clip.trimStartMilliseconds + chapter.coverFrameMilliseconds,
                    filters: [clip.filter], width: 108
                )
                guard !Task.isCancelled else { return }
                cover = frames[clip.filter]
            }
    }

    private func status(_ stage: PublishJobStage) -> some View {
        // Keep a single upload label through the handoff to the background session.
        let title = stage == .readyToUpload && publisher.activeJobID != nil
            ? PublishJobStage.uploading.displayName : stage.displayName
        let showsProgress = stage != .succeeded && stage != .canceled && stage != .failed
        let fraction = publisher.progressFraction
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                if stage == .succeeded {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(FiveQColor.success)
                } else if stage == .failed && publisher.message == nil {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if showsProgress {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(FiveQColor.action)
                    .animation(reduceMotion ? nil : .linear(duration: 0.18), value: fraction)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(showsProgress ? fraction.formatted(.percent.precision(.fractionLength(0))) : "")
        .accessibilityIdentifier("creator.publish.progress")
    }

    @ViewBuilder private func actions(_ stage: PublishJobStage) -> some View {
        if let job = publisher.currentJob {
            if publisher.activeJobID != nil || stage.isTransferring {
                Button { confirmingCancellation = true } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(FiveQColor.secondary)
                        .frame(width: 29, height: 29)
                        .background(FiveQColor.canvas, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .accessibilityLabel("Cancel publishing")
                .accessibilityIdentifier("creator.publish.cancel")
                .alert("Cancel publishing?", isPresented: $confirmingCancellation) {
                    Button("Keep Publishing", role: .cancel) {}
                    Button("Cancel Publishing", role: .destructive) {
                        guard publisher.currentJob === job else { return }
                        if publisher.activeJobID == job.id {
                            publisher.cancel()
                        } else {
                            publisher.cancel(job: job)
                        }
                    }
                } message: {
                    Text("Your video will stay in Saved Drafts.")
                }
            } else if publisher.canRetry {
                Button { publisher.retry(job: job) } label: {
                    Text("Retry")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(FiveQColor.action)
                        .fixedSize()
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(FiveQColor.wash, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                }
                .padding(.trailing, 7)
                .accessibilityIdentifier("creator.publish.retry")
            }
        }
    }
}
