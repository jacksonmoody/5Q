enum MediaOutputContract {
    static let width = 1_080
    static let height = 1_920
    static let framesPerSecond = 30

    // Target the complete MP4, including AAC and container overhead. Let
    // AVFoundation allocate more bits to motion than to the held cards.
    static func exportByteBudget(durationMilliseconds: Int) -> Int64 {
        let bitsPerSecond: Int64 = 5_500_000
        return Int64(durationMilliseconds) * bitsPerSecond / 8_000
    }
}
