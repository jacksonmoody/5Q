@preconcurrency import AVFoundation
import FiveQDomain
import SwiftUI

extension ReelChapter {
    var startTime: CMTime {
        CMTime(value: Int64(timelineStartMilliseconds), timescale: 1_000)
    }

    @MainActor
    func seek(on player: AVPlayer?) {
        // A seek on the existing item preserves pause, mute and view accounting.
        player?.seek(to: startTime, toleranceBefore: .zero, toleranceAfter: .zero)
    }
}

/// Use the published card boundaries, including custom card and clip lengths.
/// The final question stays in place through the branded ending.
struct PlayingQuestionTitle: View {
    let chapters: [ReelChapter]
    let player: AVPlayer?
    @State private var currentID: UUID?

    static func chapter(in chapters: [ReelChapter], at time: CMTime) -> ReelChapter? {
        guard time.isNumeric else { return chapters.first }
        return chapters.last { $0.startTime <= time } ?? chapters.first
    }

    var body: some View {
        let current = chapters.first { $0.id == currentID } ?? chapters.first
        Button {
            current?.seek(on: player)
        } label: {
            // Reserve the tallest title so a shorter incoming question can't
            // move the creator row through the outgoing text mid-fade.
            ZStack(alignment: .bottomLeading) {
                ForEach(chapters) { chapter in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(chapter.questionText)
                        Text("Asked by @\(chapter.asker.handle)")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .opacity(0.88)
                    }
                    .opacity(chapter.id == current?.id ? 1 : 0)
                }
                if current == nil { Text("Q&A Video") }
            }
            .animation(.easeInOut(duration: 0.3), value: current?.id)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .bottomLeading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(player == nil || current == nil)
        .accessibilityLabel(current.map { "\($0.questionText) Asked by @\($0.asker.handle)" } ?? "Q&A Video")
        .accessibilityIdentifier("video.currentQuestion")
        .accessibilityHint("Restarts this question")
        .task(id: player?.currentItem) {
            guard chapters.count > 1, let player, let item = player.currentItem else {
                currentID = nil
                return
            }
            let (ticks, continuation) = AsyncStream<CMTime>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let token = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) {
                continuation.yield($0)
            }
            defer { player.removeTimeObserver(token) }
            continuation.yield(player.currentTime())
            for await time in ticks {
                guard !Task.isCancelled, player.currentItem === item else { return }
                let next = Self.chapter(in: chapters, at: time)?.id
                if next != currentID { currentID = next }
            }
        }
    }
}
