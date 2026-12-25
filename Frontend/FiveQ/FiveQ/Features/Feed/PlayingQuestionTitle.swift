@preconcurrency import AVFoundation
import FiveQDomain
import SwiftUI

/// Use the published card boundaries, including custom card and clip lengths.
/// The final question stays in place through the branded ending.
struct PlayingQuestionTitle: View {
    let chapters: [ReelChapter]
    let player: AVPlayer?
    @State private var question: String?

    static func text(in chapters: [ReelChapter], at time: CMTime) -> String? {
        guard time.isNumeric else { return chapters.first?.questionText }
        let milliseconds = time.convertScale(1_000, method: .roundTowardZero).value
        return chapters.last { $0.timelineStartMilliseconds <= milliseconds }?.questionText
            ?? chapters.first?.questionText
    }

    var body: some View {
        Text(question ?? chapters.first?.questionText ?? "Q&A Video")
            .task(id: player?.currentItem) {
                question = chapters.first?.questionText
                guard chapters.count > 1, let player, player.currentItem != nil else { return }
                let (ticks, continuation) = AsyncStream<CMTime>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let token = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) {
                    continuation.yield($0)
                }
                defer { player.removeTimeObserver(token) }
                continuation.yield(player.currentTime())
                for await time in ticks {
                    guard !Task.isCancelled else { return }
                    let next = Self.text(in: chapters, at: time)
                    if next != question { question = next }
                }
            }
    }
}
