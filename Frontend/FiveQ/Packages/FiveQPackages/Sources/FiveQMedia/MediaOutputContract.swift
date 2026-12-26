enum MediaOutputContract {
    static let width = 1_080
    static let height = 1_920
    static let framesPerSecond = 30

    static let bitsPerSecond = 5_500_000

    // Target the complete MP4, including AAC and container overhead. Let
    // AVFoundation allocate more bits to motion than to the held cards.
    static func exportByteBudget(durationMilliseconds: Int) -> Int64 {
        Int64(durationMilliseconds) * Int64(bitsPerSecond) / 8_000
    }
}
