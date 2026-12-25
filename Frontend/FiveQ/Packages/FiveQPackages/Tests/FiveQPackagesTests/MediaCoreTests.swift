import Foundation
import FiveQDomain
import Testing
@testable import FiveQMedia

@Test func chapterTimelineIncludesTitleAnswerAndTransitionAtSixtySecondBoundary() throws {
    let chapter = makeChapter(answerDurationMilliseconds: 57_200, transition: .crossfade)
    let recipe = EditRecipe(chapters: [chapter])

    let timeline = try MediaTimelineBuilder.build(for: recipe)

    #expect(timeline.durationMilliseconds == 62_000)
    #expect(try MediaTimelineBuilder.build(for: recipe, includeEndCard: false).durationMilliseconds == 60_000)
    #expect(timeline.chapters[0].titleRange == MillisecondRange(start: 0, duration: 2_500))
    #expect(timeline.chapters[0].answerRange == MillisecondRange(start: 2_500, duration: 57_200))
    #expect(timeline.chapters[0].transitionRange == MillisecondRange(start: 59_700, duration: 300))
    #expect(timeline.chapters[0].chapterDurationMilliseconds == 60_000)
}

@Test func chapterTimelineRejectsOneMillisecondBeyondCompleteChapterLimit() {
    let chapter = makeChapter(answerDurationMilliseconds: 57_201, transition: .crossfade)
    let recipe = EditRecipe(chapters: [chapter])

    #expect(throws: MediaTimelineValidationError.chapterTooLong(
        chapterID: chapter.id,
        durationMilliseconds: 60_001
    )) {
        try MediaTimelineBuilder.build(for: recipe)
    }
}

@Test func chapterTimelineRejectsACoverAtTheExclusiveClipEnd() {
    var chapter = makeChapter(answerDurationMilliseconds: 1_000)
    chapter.coverFrameMilliseconds = 1_000

    #expect(throws: MediaTimelineValidationError.invalidCoverFrame(chapter.id)) {
        try MediaTimelineBuilder.build(for: EditRecipe(chapters: [chapter]))
    }
}

@Test func timelineRejectsUnknownRecipeVersionAndInvalidCrop() {
    let unsupported = EditRecipe(version: EditRecipe.currentVersion + 1, chapters: [makeChapter()])
    #expect(throws: MediaTimelineValidationError.unsupportedRecipeVersion(EditRecipe.currentVersion + 1)) {
        try MediaTimelineBuilder.build(for: unsupported)
    }

    var invalidChapter = makeChapter()
    let clip = invalidChapter.clip!
    invalidChapter.clip = ClipEdit(
        source: clip.source,
        trimEndMilliseconds: clip.trimEndMilliseconds,
        crop: NormalizedCrop(x: 0.8, y: 0, width: 0.3, height: 1)
    )
    #expect(throws: MediaTimelineValidationError.invalidCrop(invalidChapter.id)) {
        try MediaTimelineBuilder.build(for: EditRecipe(chapters: [invalidChapter]))
    }
}

@Test func transitionOverlayColorUsesOnlyTheApplicableTransitionColor() {
    let selectedAccent = TransitionAccentColor(red: 210, green: 45, blue: 130)
    var colorDip = makeChapter(transition: .colorDip)
    colorDip.transitionAccentColor = selectedAccent

    let terminalCrossfade = makeChapter(transition: .crossfade)
    let nonterminalCrossfade = makeChapter(transition: .crossfade)
    let cut = makeChapter(transition: .cut)

    #expect(MediaCompositionBuilder.transitionOverlayColor(
        for: colorDip,
        isLastChapter: false
    ) == selectedAccent)
    #expect(MediaCompositionBuilder.transitionOverlayColor(
        for: terminalCrossfade,
        isLastChapter: true
    ) == .black)
    #expect(MediaCompositionBuilder.transitionOverlayColor(
        for: nonterminalCrossfade,
        isLastChapter: false
    ) == nil)
    #expect(MediaCompositionBuilder.transitionOverlayColor(
        for: cut,
        isLastChapter: false
    ) == nil)
    #expect(MediaCompositionBuilder.transitionOverlayColor(
        for: cut,
        isLastChapter: true
    ) == nil)
}

@Test func accentTitlePaletteUsesTheSelectedChapterAccent() throws {
    let selectedAccent = TransitionAccentColor(red: 244, green: 196, blue: 84)
    let palette = TitlePalette(theme: .accent, accentColor: selectedAccent)
    let background = try #require(palette.background.components)
    let primaryText = try #require(palette.primaryText.components)

    #expect(abs(background[0] - CGFloat(selectedAccent.redComponent)) < 0.000_1)
    #expect(abs(background[1] - CGFloat(selectedAccent.greenComponent)) < 0.000_1)
    #expect(abs(background[2] - CGFloat(selectedAccent.blueComponent)) < 0.000_1)
    #expect(primaryText[0] == 0)
}

@Test func colorDipRevealsTheIncomingTitleCardDuringItsSecondHalf() {
    let titleRange = MillisecondRange(start: 13_300, duration: 3_000)
    let timing = MediaCompositionBuilder.titleCardAnimationTiming(
        priorTransition: .colorDip,
        priorDurationMilliseconds: 300,
        titleRange: titleRange
    )

    #expect(timing.enterDurationMilliseconds == 0)
    #expect(timing.beginMilliseconds == 13_150)
    #expect(timing.visibleDurationMilliseconds == 3_150)
    #expect(MediaCompositionBuilder.dipOpacityValues(revealsNextChapter: true) == [0, 1, 0])
    #expect(MediaCompositionBuilder.dipOpacityValues(revealsNextChapter: false) == [0, 1, 1])
}

@Test(arguments: [100, 900, 2_000])
func incomingTitleTimingUsesTheOutgoingDuration(_ duration: Int) {
    let title = MillisecondRange(start: 10_000, duration: 2_500)
    let fade = MediaCompositionBuilder.titleCardAnimationTiming(
        priorTransition: .crossfade, priorDurationMilliseconds: duration, titleRange: title
    )
    #expect(fade.enterDurationMilliseconds == duration)
    #expect(fade.beginMilliseconds == title.start - duration)
    let dip = MediaCompositionBuilder.titleCardAnimationTiming(
        priorTransition: .colorDip, priorDurationMilliseconds: duration, titleRange: title
    )
    #expect(dip.enterDurationMilliseconds == 0)
    #expect(dip.beginMilliseconds == title.start - duration / 2)
    #expect(dip.visibleDurationMilliseconds == title.duration + duration / 2)
}

@Test func mediaFileInspectorComputesChecksumAndRequiresFastStart() async throws {
    let inspector = MediaFileInspector(readChunkSize: 4_096)
    let fastStartURL = temporaryURL(name: "fast-start", extension: "mp4")
    let slowStartURL = temporaryURL(name: "slow-start", extension: "mp4")
    defer {
        try? FileManager.default.removeItem(at: fastStartURL)
        try? FileManager.default.removeItem(at: slowStartURL)
    }

    let fileType = isoBox(type: "ftyp", payload: Data("isom0000".utf8))
    let movie = isoBox(type: "moov")
    let media = isoBox(type: "mdat", payload: Data([1, 2, 3, 4]))
    try (fileType + movie + media).write(to: fastStartURL)
    try (fileType + media + movie).write(to: slowStartURL)

    let inspection = try await inspector.inspectMP4(at: fastStartURL)
    #expect(inspection.sha256.count == 64)
    #expect(inspection.fileTypeOffset == 0)
    #expect(inspection.movieMetadataOffset < inspection.mediaDataOffset)
    #expect(inspection.isOptimizedForNetworkUse)

    await #expect(throws: MediaContainerInspectionError.movieMetadataFollowsMediaData) {
        try await inspector.inspectMP4(at: slowStartURL)
    }
}

@Test func playbackAssetFactoryAcceptsOnlyScopedCloudFrontCookieSet() throws {
    let validSession = try decodePlaybackSession(cookiePath: "/published/reel-id/")
    let asset = try PlaybackAssetFactory.makeAsset(
        session: validSession,
        now: ISO8601DateFormatter().date(from: "2098-01-01T00:00:00Z")!
    )
    #expect(asset.url == validSession.mediaURL)

    let invalidSession = try decodePlaybackSession(cookiePath: "/published/another-reel/")
    #expect(throws: PlaybackAssetError.cookiePathDoesNotMatch("CloudFront-Policy")) {
        try PlaybackAssetFactory.makeAsset(
            session: invalidSession,
            now: ISO8601DateFormatter().date(from: "2098-01-01T00:00:00Z")!
        )
    }
}

@Test func backgroundUploadRejectsStaleContentLengthBeforeCreatingTask() async throws {
    let fileURL = temporaryURL(name: "upload-length", extension: "mp4")
    defer { try? FileManager.default.removeItem(at: fileURL) }
    let file = isoBox(type: "ftyp", payload: Data("isom0000".utf8))
        + isoBox(type: "moov")
        + isoBox(type: "mdat", payload: Data([1, 2, 3, 4]))
    try file.write(to: fileURL)
    let actualByteCount = Int64(file.count)
    let instruction = UploadInstruction(
        url: URL(string: "https://uploads.example.com/incoming/opaque.mp4?signature=opaque")!,
        expiresAt: Date.now.addingTimeInterval(3_600),
        requiredHeaders: [
            "Content-Type": "video/mp4",
            "Content-Length": String(actualByteCount + 1),
            "x-amz-server-side-encryption": "AES256",
            "x-amz-checksum-sha256": "not-reached",
            "If-None-Match": "*",
        ]
    )
    let uploader = try BackgroundUploadCoordinator(
        sessionIdentifier: "com.fiveq.tests.\(UUID().uuidString)"
    )

    await #expect(throws: BackgroundUploadError.byteCountMismatch(
        expected: actualByteCount + 1,
        actual: actualByteCount
    )) {
        try await uploader.enqueue(
            fileURL: fileURL,
            instruction: instruction,
            publishJobID: UUID()
        )
    }
}

@Test func backgroundUploadRequiresTheSignedWriteOncePrecondition() async throws {
    let fileURL = temporaryURL(name: "upload-precondition", extension: "mp4")
    defer { try? FileManager.default.removeItem(at: fileURL) }
    let file = isoBox(type: "ftyp", payload: Data("isom0000".utf8))
        + isoBox(type: "moov")
        + isoBox(type: "mdat", payload: Data([1, 2, 3, 4]))
    try file.write(to: fileURL)
    let inspection = try await MediaFileInspector().inspectMP4(at: fileURL)
    let instruction = UploadInstruction(
        url: URL(string: "https://uploads.example.com/incoming/opaque.mp4?signature=opaque")!,
        expiresAt: Date.now.addingTimeInterval(3_600),
        requiredHeaders: [
            "Content-Type": "video/mp4",
            "Content-Length": String(file.count),
            "x-amz-server-side-encryption": "AES256",
            "x-amz-checksum-sha256": base64Checksum(fromHex: inspection.sha256),
        ]
    )
    let uploader = try BackgroundUploadCoordinator(
        sessionIdentifier: "com.fiveq.tests.\(UUID().uuidString)"
    )

    await #expect(throws: BackgroundUploadError.missingRequiredHeader("If-None-Match")) {
        try await uploader.enqueue(
            fileURL: fileURL,
            instruction: instruction,
            publishJobID: UUID()
        )
    }
}

private func makeChapter(
    answerDurationMilliseconds: Int = 10_000,
    transition: ChapterTransition = .cut
) -> EditChapter {
    EditChapter(
        questionID: UUID(),
        questionText: "What did you learn today?",
        asker: ProfileSummary(id: UUID(), handle: "asker", displayName: "Asker"),
        clip: ClipEdit(
            source: LocalMediaReference(relativePath: "clips/answer.mov"),
            trimStartMilliseconds: 0,
            trimEndMilliseconds: answerDurationMilliseconds,
            filter: .normal,
            crop: .fullFrame
        ),
        titleCardDurationMilliseconds: 2_500,
        transition: transition
    )
}

private func isoBox(type: String, payload: Data = Data()) -> Data {
    let size = UInt32(8 + payload.count)
    var result = Data([
        UInt8((size >> 24) & 0xff),
        UInt8((size >> 16) & 0xff),
        UInt8((size >> 8) & 0xff),
        UInt8(size & 0xff),
    ])
    result.append(contentsOf: type.utf8)
    result.append(payload)
    return result
}

private func temporaryURL(name: String, extension fileExtension: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("fiveq-\(name)-\(UUID().uuidString)")
        .appendingPathExtension(fileExtension)
}

private func base64Checksum(fromHex hex: String) -> String {
    var bytes: [UInt8] = []
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        bytes.append(UInt8(hex[index ..< next], radix: 16)!)
        index = next
    }
    return Data(bytes).base64EncodedString()
}

private func decodePlaybackSession(cookiePath: String) throws -> PlaybackSession {
    let names = ["CloudFront-Policy", "CloudFront-Signature", "CloudFront-Key-Pair-Id"]
    let cookies = names.map { name in
        """
        {
          "name": "\(name)",
          "value": "opaque-value",
          "domain": ".media.example.com",
          "path": "\(cookiePath)",
          "expiresAt": "2099-01-01T00:00:00Z",
          "secure": true,
          "httpOnly": true
        }
        """
    }
    .joined(separator: ",")
    let json = """
    {
      "reelId": "00000000-0000-0000-0000-000000000001",
      "mediaUrl": "https://media.example.com/published/reel-id/video.mp4",
      "expiresAt": "2099-01-01T00:00:00Z",
      "cookies": [\(cookies)]
    }
    """
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(PlaybackSession.self, from: Data(json.utf8))
}
