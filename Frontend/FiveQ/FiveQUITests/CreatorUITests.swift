import XCTest

#if DEBUG && targetEnvironment(simulator)
@preconcurrency import AVFoundation

final class VideoFixture {
    static func makeLoopedVideo(at file: URL, seconds: Double) async throws {
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "FiveQSample", withExtension: "mp4"))
        // Compress the short sample once, then loop both tracks without re-encoding the full clip.
        let compact = file.deletingPathExtension().appendingPathExtension("mp4")
        defer { try? FileManager.default.removeItem(at: compact) }
        let compress = try XCTUnwrap(AVAssetExportSession(
            asset: AVURLAsset(url: sample),
            presetName: seconds > 60 ? AVAssetExportPresetLowQuality : AVAssetExportPresetPassthrough
        ))
        try await compress.export(to: compact, as: .mp4)
        let source = AVURLAsset(url: compact)
        let movie = AVMutableComposition()
        let length = CMTime(seconds: seconds, preferredTimescale: 600)
        for type in [AVMediaType.video, .audio] {
            let tracks = try await source.loadTracks(withMediaType: type)
            let input = try XCTUnwrap(tracks.first)
            let range = try await input.load(.timeRange)
            guard range.duration.isNumeric, range.duration > .zero else { throw CocoaError(.fileReadCorruptFile) }
            let track = try XCTUnwrap(movie.addMutableTrack(
                withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid
            ))
            var cursor = CMTime.zero
            while cursor < length {
                let part = CMTimeRange(start: range.start, duration: min(range.duration, length - cursor))
                try track.insertTimeRange(part, of: input, at: cursor)
                cursor = cursor + part.duration
            }
        }
        let export = try XCTUnwrap(AVAssetExportSession(asset: movie, presetName: AVAssetExportPresetPassthrough))
        try await export.export(to: file, as: .mov)
        let tracks = try await AVURLAsset(url: file).loadTracks(withMediaType: .video)
        let video = try XCTUnwrap(tracks.first)
        let range = try await video.load(.timeRange)
        XCTAssertEqual(range.duration.seconds, seconds, accuracy: 0.1)
    }
}

@MainActor
final class CreatorUITests: XCTestCase {
    func testCreateResumeAndDeleteDraftWithoutCamera() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-fiveq-social-tests"]
        app.launchEnvironment["FIVEQ_TEST_VIDEO"] = Bundle(for: Self.self)
            .url(forResource: "FiveQSample", withExtension: "mp4")?.path
        app.launch()
        tap(app.buttons["Answer"].firstMatch)
        let question = app.buttons["answer.question.6AD606D3-F175-4CE1-84DC-C3AD8F0348C1"]
        tap(question)
        tap(app.buttons["answer.record"])

        let importButton = app.buttons["creator.import"]
        XCTAssertTrue(importButton.waitForExistence(timeout: 8))
        XCTAssertTrue(importButton.isEnabled)
        XCTAssertTrue(app.staticTexts["You can import a video instead."].exists)
        captureScreen("Recording unavailable", in: app)
        XCTAssertFalse(app.buttons["Cancel"].exists)
        XCTAssertEqual(app.buttons["creator.cancelCapture"].label, "Back")
        tap(app.buttons["creator.cancelCapture"])
        XCTAssertTrue(importButton.waitForNonExistence(timeout: 6))
        XCTAssertTrue(app.buttons["Continue Recording"].waitForExistence(timeout: 6))
        tap(app.buttons["creator.close"])

        let draft = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'answer.draft.'")).firstMatch
        tap(draft)
        XCTAssertTrue(app.buttons["Continue Recording"].waitForExistence(timeout: 6))
        tap(app.buttons["creator.close"])

        XCTAssertTrue(draft.wait(for: \.isHittable, toEqual: true, timeout: 6))
        draft.swipeLeft()
        let delete = app.buttons["Delete draft"]
        if delete.waitForExistence(timeout: 1) { delete.tap() }
        XCTAssertTrue(draft.waitForNonExistence(timeout: 6))
        XCTAssertTrue(question.exists)
    }

    func testCloseFreshAnswerAndReopenSavedVideo() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-fiveq-social-tests"]
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "FiveQSample", withExtension: "mp4"))
        app.launchEnvironment["FIVEQ_TEST_VIDEO"] = sample.path
        app.launchEnvironment["FIVEQ_TEST_CAPTURE_URL"] = sample.path
        app.launch()
        tap(app.buttons["Answer"].firstMatch)
        let question = app.buttons["answer.question.6AD606D3-F175-4CE1-84DC-C3AD8F0348C1"]
        tap(question)
        tap(app.buttons["answer.record"])

        // Closing from Answer resets the same model the outgoing editor was rendering.
        let close = app.buttons["creator.close"]
        XCTAssertTrue(app.buttons["creator.publish"].waitForExistence(timeout: 10))
        tap(close)
        let draft = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'answer.draft.'")).firstMatch
        XCTAssertTrue(draft.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(question.exists)
        tap(draft)
        XCTAssertTrue(app.buttons["creator.publish"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["creator.publish"].isEnabled)
        tap(app.buttons["creator.editor.play"])
        tap(close)
        XCTAssertTrue(draft.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertEqual(app.state, .runningForeground)
        captureScreen("Saved after closing", in: app)
    }

    func testCustomizeAndPreviewSavedAnswers() throws {
        if #available(iOS 27.1, *), let hinge = XCUIDevice.shared.hinge {
            let initialAngle = hinge.angle
            defer { hinge.angle = initialAngle }
            hinge.angle = 0
            try customizeAnswers { expanded in
                hinge.angle = expanded ? .pi : 0
            }
        } else {
            try customizeAnswers()
        }
    }

    private func openEditor(
        appearance: String? = nil, fullSource: URL? = nil, extraArguments: [String] = [],
        publicationGate: URL? = nil
    ) throws -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["FIVEQ_TEST_APPEARANCE"] = appearance
        app.launchEnvironment["FIVEQ_TEST_PUBLISH_GATE"] = publicationGate?.path
        app.launchArguments = ["-fiveq-social-tests", "-fiveq-creator-draft"] + extraArguments
        if fullSource != nil { app.launchArguments.append("-fiveq-full-source-draft") }
        app.launchEnvironment["FIVEQ_TEST_VIDEO"] = try XCTUnwrap(
            fullSource ?? Bundle(for: Self.self).url(forResource: "FiveQSample", withExtension: "mp4")
        ).path
        app.launch()
        tap(app.buttons["Answer"].firstMatch)
        if extraArguments.contains("-fiveq-test-publish") {
            XCTAssertTrue(app.buttons[publishQuestionID].waitForExistence(timeout: 12))
        }
        let draft = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'answer.draft.'")).firstMatch
        tap(draft)
        XCTAssertTrue(app.staticTexts["Edit Video"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["creator.publish"].isEnabled)
        return app
    }

    private let publishQuestionID = "answer.question.6AD606D3-F175-4CE1-84DC-C3AD8F0348C1"

    private func confirmPublishAndReturnToAnswer(in app: XCUIApplication) {
        tap(app.buttons["creator.publish"])
        tap(app.buttons["Publish Video"])
        XCTAssertTrue(app.buttons["creator.close"].waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Answer"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["creator.publish"].exists)
    }

    func testPublishingReturnsToAnswerAndCancelRestoresDraft() async throws {
        // Keep the real local render running long enough to exercise cancellation.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: file) }
        try await VideoFixture.makeLoopedVideo(at: file, seconds: 180)
        let app = try openEditor(fullSource: file, extraArguments: ["-fiveq-test-publish"])
        defer { app.terminate() }
        let question = app.buttons[publishQuestionID]
        let draft = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'answer.draft.'")).firstMatch
        let statuses = app.descendants(matching: .any).matching(identifier: "creator.publish.progress")
        let cancel = app.buttons["creator.publish.cancel"]
        confirmPublishAndReturnToAnswer(in: app)
        XCTAssertTrue(cancel.wait(for: \.isHittable, toEqual: true, timeout: 12))
        XCTAssertEqual(statuses.count, 1)
        XCTAssertEqual(cancel.label, "Cancel publishing")
        XCTAssertGreaterThanOrEqual(cancel.frame.width, 44)
        XCTAssertGreaterThanOrEqual(cancel.frame.height, 44)
        XCTAssertFalse(question.exists)
        XCTAssertFalse(draft.exists)
        captureScreen("Publishing on Answer", in: app)
        cancel.tap()
        let confirmation = app.alerts["Cancel publishing?"]
        tap(confirmation.buttons["Keep Publishing"])
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 6))
        XCTAssertFalse(draft.exists)
        tap(cancel)
        tap(confirmation.buttons["Cancel Publishing"])
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 20))
        XCTAssertTrue(draft.waitForExistence(timeout: 15))
        XCTAssertTrue(question.waitForExistence(timeout: 15))
        captureScreen("Draft and question restored after cancel", in: app)
    }

    func testNewAnswerPublishesAfterLeavingAnswer() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let movie = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "FiveQSample", withExtension: "mp4"))
        app.launchArguments = ["-fiveq-social-tests", "-fiveq-test-publish"]
        app.launchEnvironment["FIVEQ_TEST_VIDEO"] = movie.path
        app.launchEnvironment["FIVEQ_TEST_CAPTURE_URL"] = movie.path
        app.launch()
        tap(app.buttons["Answer"].firstMatch)
        let question = app.buttons[publishQuestionID]
        tap(question)
        tap(app.buttons["answer.record"])
        XCTAssertTrue(app.buttons["creator.publish"].waitForExistence(timeout: 15))
        confirmPublishAndReturnToAnswer(in: app)
        XCTAssertFalse(question.exists)
        tap(app.buttons["Me"].firstMatch)
        let success = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == 'Video published'")
        ).firstMatch
        XCTAssertTrue(success.waitForExistence(timeout: 90))
        captureScreen("Published on Me", in: app)
        tap(app.buttons["Answer"].firstMatch)
        XCTAssertTrue(app.buttons["answer.shareProfile"].waitForExistence(timeout: 8))
        XCTAssertFalse(question.exists)
        XCTAssertFalse(app.buttons["creator.publish"].exists)
    }

    // Release validation explicitly. The same tests can inspect the pending
    // video even when rendering finishes before the first tab switch.
    private func openPendingVideo(gate: URL, failFirstUpload: Bool = false) throws -> XCUIApplication {
        var arguments = ["-fiveq-test-publish", "-fiveq-full-source-draft"]
        if failFirstUpload { arguments.append("-fiveq-test-publish-failure") }
        let app = try openEditor(extraArguments: arguments, publicationGate: gate)
        confirmPublishAndReturnToAnswer(in: app)
        XCTAssertFalse(app.buttons[publishQuestionID].exists)
        tap(app.buttons["Me"].firstMatch)
        assertPendingTile(in: app)
        return app
    }

    private func assertPendingTile(in app: XCUIApplication) {
        let pending = app.buttons["me.pendingVideo"]
        XCTAssertTrue(pending.waitForExistence(timeout: 8))
        if !pending.isHittable { app.swipeUp() }
        XCTAssertTrue(pending.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(pending.label, "What makes a question worth answering?")
        XCTAssertEqual(app.buttons.matching(identifier: "me.pendingVideo").count, 1)
        XCTAssertFalse(app.buttons["me.video"].exists)
        XCTAssertFalse(app.staticTexts["No Videos Yet"].exists)
        XCTAssertFalse(app.staticTexts["Video published"].exists)
    }

    private func assertPublishedTile(in app: XCUIApplication) {
        let live = app.buttons["me.video"]
        XCTAssertTrue(live.waitForExistence(timeout: 90))
        XCTAssertTrue(app.buttons["me.pendingVideo"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(identifier: "me.video").count, 1)
        XCTAssertEqual(live.label, "What makes a question worth answering?")
        XCTAssertFalse(app.buttons["publish.retry"].exists)
        captureScreen("One live video on Me", in: app)
    }

    func testPendingProfileVideoPreviewsThenPublishes() throws {
        if #available(iOS 27.1, *), let hinge = XCUIDevice.shared.hinge {
            let angle = hinge.angle
            defer { hinge.angle = angle }
            hinge.angle = .pi
            try previewAndPublish()
        } else {
            try previewAndPublish()
        }
    }

    private func previewAndPublish() throws {
        let gate = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: gate) }
        let app = try openPendingVideo(gate: gate)
        captureScreen("Publishing privately on Me", in: app)
        tap(app.buttons["me.pendingVideo"])
        let player = app.buttons["me.pendingPreview"]
        XCTAssertTrue(player.wait(for: \.label, toEqual: "Pause video", timeout: 15))
        tap(player)
        XCTAssertTrue(player.wait(for: \.label, toEqual: "Play video", timeout: 5))
        for label in ["Share Video", "Comments", "Like Video", "Unlike Video", "video.details"] {
            XCTAssertFalse(app.buttons[label].exists)
        }
        captureScreen("Private playback before publishing", in: app)
        tap(player)
        XCTAssertTrue(player.wait(for: \.label, toEqual: "Pause video", timeout: 5))
        tap(app.buttons["me.closePendingPreview"])
        assertPendingTile(in: app)
        try Data().write(to: gate)
        assertPublishedTile(in: app)
        tap(app.buttons["me.video"])
        XCTAssertTrue(app.buttons["Share Video"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Like Video"].exists)
        XCTAssertTrue(app.buttons["Comments"].exists)
        XCTAssertFalse(app.buttons["me.pendingPreview"].exists)
    }

    func testFailedProfileVideoCanRetry() throws {
        let gate = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: gate) }
        let app = try openPendingVideo(gate: gate, failFirstUpload: true)
        try Data().write(to: gate)
        let retry = app.buttons["publish.retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 90))
        try FileManager.default.removeItem(at: gate)
        XCTAssertTrue(app.buttons["me.pendingVideo"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["me.video"].exists)
        XCTAssertTrue(app.staticTexts["No Videos Yet"].waitForExistence(timeout: 5))
        captureScreen("Failure removes the private video", in: app)
        tap(retry)
        assertPendingTile(in: app)
        try Data().write(to: gate)
        assertPublishedTile(in: app)
    }

    func testFailedPublishRestoresDraftAndRetryPublishes() throws {
        let app = try openEditor(extraArguments: ["-fiveq-test-publish", "-fiveq-test-publish-failure"])
        let question = app.buttons[publishQuestionID]
        let draft = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'answer.draft.'")).firstMatch
        let retry = app.buttons["publish.retry"]
        let success = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Video published'")).firstMatch
        confirmPublishAndReturnToAnswer(in: app)
        XCTAssertTrue(retry.waitForExistence(timeout: 90))
        XCTAssertTrue(draft.waitForExistence(timeout: 5))
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        captureScreen("Publish failed with draft and question restored", in: app)

        tap(retry)
        XCTAssertTrue(success.waitForExistence(timeout: 90))
        captureScreen("Video published after retry", in: app)
        XCTAssertTrue(draft.waitForNonExistence(timeout: 10))
        XCTAssertTrue(question.waitForNonExistence(timeout: 10))
        XCTAssertFalse(retry.exists)
    }

    func testLongDraftWarnsOnlyOnPublishAndCanBeTrimmed() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: file) }
        try await VideoFixture.makeLoopedVideo(at: file, seconds: 600)

        // The title card and ending push a ten-minute answer over the publishing limit.
        let app = try openEditor(fullSource: file)
        let warning = app.alerts["Video exceeds the limit"]
        let publish = app.buttons["creator.publish"]
        XCTAssertFalse(warning.exists)
        captureScreen("Ten minute answer", in: app)
        tap(publish)
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        XCTAssertTrue(warning.staticTexts["Trim at least 5 seconds to publish"].exists)
        XCTAssertFalse(app.buttons["Publish Video"].exists)
        captureScreen("Publish duration alert", in: app)
        tap(warning.buttons["Keep Editing"])
        XCTAssertTrue(warning.waitForNonExistence(timeout: 5))

        trimStart(in: app)
        tap(publish)
        XCTAssertTrue(app.buttons["Publish Video"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.staticTexts["Publish to 5Q?"].exists)
        XCTAssertFalse(warning.exists)
        captureScreen("Confirmation after trim", in: app)
        tap(app.buttons["Cancel"])
    }

    func testPreviewUsesNativeClose() throws {
        let app = try openEditor()
        for _ in 0..<2 {
            tap(app.buttons["creator.preview"])
            Thread.sleep(forTimeInterval: 4)
            captureScreen("Preview playing", in: app)
            dismissPreview(in: app)
        }
    }

    private func dismissPreview(in app: XCUIApplication) {
        XCTAssertFalse(app.buttons["preview.close"].exists)
        XCTAssertTrue(app.buttons["preview.cancel"].waitForNonExistence(timeout: 8))
        let close = app.buttons["Close Button"]
        let editor = app.buttons["creator.preview"]
        // A tap can reveal controls instead of closing if AVKit hides them
        // before the event arrives. Reuse the measured center in that case.
        let reveal = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        if !close.exists { reveal.tap() }
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        let target = close.frame
        let closePoint = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: target.midX, dy: target.midY))
        captureScreen("Preview controls", in: app)
        for _ in 0..<3 {
            closePoint.tap()
            if editor.wait(for: \.isHittable, toEqual: true, timeout: 1.5) { return }
        }
        XCTAssertTrue(editor.wait(for: \.isHittable, toEqual: true, timeout: 5))
    }

    func testPhoneEditorPanels() throws {
        try runEditorPanels(appearance: "light")
    }

    func testDarkEditorPanels() throws {
        try runEditorPanels(appearance: "dark")
    }

    private func runEditorPanels(appearance: String) throws {
        if #available(iOS 27.1, *), let hinge = XCUIDevice.shared.hinge {
            let initialAngle = hinge.angle
            defer { hinge.angle = initialAngle }
            hinge.angle = 0
            try checkPhonePanels(appearance: appearance)
        } else {
            try checkPhonePanels(appearance: appearance)
        }
    }

    private func checkPhonePanels(appearance: String) throws {
        let app = try openEditor(appearance: appearance)
        let play = app.buttons["creator.editor.play"]
        XCTAssertTrue(play.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        func capture(_ screen: String) { captureScreen(screen, in: app) }
        func panel(_ name: String, _ screen: String) {
            let button = app.buttons["creator.tool." + name]
            // A partially clipped button can still pass a hit test.
            XCTAssertTrue(app.frame.contains(button.frame), "Clipped \(name) in \(screen)")
            tap(button)
            XCTAssertTrue(button.isSelected)
            capture(screen)
        }
        capture("editor")
        for name in ["trim", "filter", "crop", "cover", "replace"] {
            panel(name, name)
        }
        tap(app.buttons["creator.timeline.title.1"])
        panel("background", "background")
        tap(app.buttons["creator.theme.accent"])
        for name in ["font", "alignment", "entrance", "duration"] {
            panel(name, name)
        }
        XCTAssertFalse(app.buttons["creator.tool.transition"].exists)
        tap(app.buttons["creator.timeline.clip.1"])
        tap(app.buttons["creator.timeline.title.2"])
        panel("alignment", "alignment-default")
        XCTAssertTrue(app.buttons["creator.title.alignment.leading"].isSelected)
        tap(app.buttons["creator.title.alignment.center"])
        XCTAssertTrue(app.buttons["creator.title.alignment.center"].isSelected)
        XCTAssertFalse(app.buttons["creator.tool.transition"].exists)
        tap(app.buttons["creator.timeline.clip.2"])
        tap(app.buttons["creator.tool.crop"])
        tap(app.buttons["creator.crop.Fit"])
        XCTAssertTrue(app.buttons["creator.crop.Fit"].isSelected)
        tap(app.buttons["creator.crop.Square"])
        tap(app.buttons["creator.crop.color.ocean"])
        XCTAssertTrue(app.buttons["creator.crop.color.ocean"].isSelected)
        XCTAssertTrue(play.wait(for: \.isEnabled, toEqual: true, timeout: 6))
        capture("last-clip")
        let music = app.buttons["creator.editor.music"]
        tap(music)
        tap(app.buttons["music.genre.Acoustic"])
        let add = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'music.choose.'")).firstMatch
        let preview = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'music.play.'")).firstMatch
        XCTAssertFalse(add.exists)
        tap(preview)
        XCTAssertTrue(add.waitForExistence(timeout: 4))
        capture("library")
        tap(preview)
        XCTAssertTrue(add.exists)
        tap(add)
        tap(music)
        capture("mix")
        tap(app.buttons["creator.music.applyAll"])
        capture("apply")
        tap(app.buttons["Cancel"])
        XCTAssertTrue(app.buttons["creator.music.applyAll"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        tap(app.buttons["creator.music.applyAll"])
        tap(app.buttons["Apply to All Answers"])
        tap(app.buttons["creator.mix.done"])
        tap(app.buttons["creator.order"])
        XCTAssertTrue(app.buttons["Move Back"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(app.staticTexts["Jump to Answer"].exists)
        XCTAssertFalse(app.buttons["Move Forward"].isEnabled)
        capture("order")
        tap(app.buttons["Move Back"])
        XCTAssertTrue(app.buttons["creator.timeline.clip.1"].wait(for: \.isSelected, toEqual: true, timeout: 5))
        tap(app.buttons["creator.order"])
        XCTAssertFalse(app.buttons["Move Back"].isEnabled)
        tap(app.buttons["Move Forward"])
        XCTAssertTrue(app.buttons["creator.timeline.clip.2"].wait(for: \.isSelected, toEqual: true, timeout: 5))
        tap(app.buttons["creator.preview"])
        Thread.sleep(forTimeInterval: 1)
        capture("preview")
        dismissPreview(in: app)
        tap(app.buttons["creator.publish"])
        XCTAssertTrue(app.buttons["Publish Video"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.staticTexts["Publish to 5Q?"].exists)
        capture("publish")
        tap(app.buttons["Cancel"])
        tap(app.buttons["creator.close"])
    }

    private func customizeAnswers(resize: ((Bool) -> Void)? = nil) throws {
        let app = try openEditor()
        let draft = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'answer.draft.'")).firstMatch
        func reveal(_ element: XCUIElement) {
            for _ in 0 ..< 4 where !element.isHittable { app.swipeUp(velocity: .slow) }
        }
        func option(_ name: String, _ choice: String) {
            let tool = app.buttons["creator.tool." + name]
            if !tool.isHittable {
                app.buttons["creator.tool.font"].firstMatch.swipeLeft()
            }
            tap(tool)
            tap(app.buttons["creator." + choice])
        }
        func capture(_ name: String) { captureScreen(name, in: app) }
        let play = app.buttons["creator.editor.play"]
        let music = app.buttons["creator.editor.music"]
        XCTAssertTrue(play.waitForExistence(timeout: 12))
        option("filter", "filter.vivid")
        capture("Live filter")
        option("crop", "crop.Square")
        capture("Square crop")
        tap(app.buttons["creator.crop.Fill"])
        XCTAssertTrue(app.buttons["creator.crop.Fill"].isSelected)
        trimStart(in: app)
        capture("Trim handles")
        tap(app.buttons["creator.tool.cover"])
        let playhead = app.descendants(matching: .any).matching(identifier: "creator.timeline.scrub").firstMatch
        let center = playhead.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.2, thenDragTo: center.withOffset(CGVector(dx: -25, dy: 0)))
        tap(app.buttons["creator.cover.set"])
        let title = app.buttons["creator.timeline.title.1"]
        tap(title)
        option("background", "theme.accent")
        option("font", "title.font.serif")
        option("entrance", "title.entrance.slide")
        XCTAssertTrue(play.wait(for: \.label, toEqual: "Play", timeout: 6))
        Thread.sleep(forTimeInterval: 1)
        capture("Title design")
        if let resize {
            resize(true)
            let deadline = Date.now.addingTimeInterval(8)
            while app.frame.width < 600 && Date.now < deadline { Thread.sleep(forTimeInterval: 0.2) }
            XCTAssertGreaterThan(app.frame.width, 600)
            XCTAssertTrue(app.buttons["creator.title.alignment.leading"].wait(for: \.isHittable, toEqual: true, timeout: 8))
            tap(app.buttons["creator.title.alignment.leading"])
            capture("Expanded title design")
            tap(app.buttons["creator.timeline.clip.1"])
            XCTAssertTrue(app.buttons["creator.filter.vivid"].waitForExistence(timeout: 6))
            XCTAssertTrue(app.buttons["creator.filter.vivid"].isSelected)
            capture("Expanded video controls")
            tap(title)
        }
        XCTAssertFalse(app.buttons["creator.tool.transition"].exists)
        tap(music)
        tap(app.buttons["music.genre.Acoustic"])
        let firstPlay = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'music.play.'")).firstMatch
        XCTAssertEqual(firstPlay.label, "Preview Juniper")
        tap(firstPlay)
        XCTAssertTrue(firstPlay.wait(for: \.label, toEqual: "Pause Juniper", timeout: 5))
        tap(firstPlay)
        XCTAssertTrue(firstPlay.wait(for: \.label, toEqual: "Resume Juniper", timeout: 5))
        tap(firstPlay)
        XCTAssertTrue(firstPlay.wait(for: \.label, toEqual: "Pause Juniper", timeout: 5))
        tap(app.buttons["music.genre.all"])
        tap(firstPlay)
        XCTAssertTrue(firstPlay.wait(for: \.label, toEqual: "Pause Window Seat", timeout: 5))
        capture("Music library")
        tap(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'music.choose.'")).firstMatch)
        tap(music)
        let level = app.sliders["creator.music.level"]
        reveal(level)
        level.adjust(toNormalizedSliderPosition: 0.25)
        let apply = app.buttons["creator.music.applyAll"]
        reveal(apply)
        tap(apply)
        tap(app.buttons["Apply to All Answers"])
        capture("Answer mix")
        tap(app.buttons["creator.mix.done"])
        if let resize {
            resize(false)
            let deadline = Date.now.addingTimeInterval(8)
            while app.frame.width >= 600 && Date.now < deadline { Thread.sleep(forTimeInterval: 0.2) }
            XCTAssertLessThan(app.frame.width, 600)
            XCTAssertTrue(play.wait(for: \.isHittable, toEqual: true, timeout: 8))
            capture("Outer timeline")
        }
        tap(play)
        Thread.sleep(forTimeInterval: 2.5)
        tap(play)
        tap(app.buttons["creator.preview"])
        Thread.sleep(forTimeInterval: 12.5)
        XCTAssertFalse(app.staticTexts["Preview Unavailable"].exists)
        dismissPreview(in: app)
        tap(app.buttons["creator.publish"])
        let confirm = app.buttons["Publish Video"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertTrue(confirm.isEnabled)
        tap(app.buttons["Cancel"])
        tap(app.buttons["creator.close"])
        tap(draft)
        tap(app.buttons["creator.timeline.title.2"])
        tap(app.buttons["creator.timeline.clip.2"])
        XCTAssertTrue(music.label.contains("Window Seat"))
        tap(app.buttons["creator.order"])
        tap(app.buttons["Move Back"])
        tap(app.buttons["creator.order"])
        tap(app.buttons["Move Forward"])
        XCTAssertTrue(app.buttons["creator.timeline.clip.2"].wait(for: \.isSelected, toEqual: true, timeout: 5))
        tap(music)
        let remove = app.buttons["creator.music.remove"]
        reveal(remove)
        tap(remove)
        XCTAssertTrue(remove.waitForNonExistence(timeout: 5))
        XCTAssertTrue(music.waitForExistence(timeout: 5))
        tap(app.buttons["creator.close"])
    }

    private func trimStart(in app: XCUIApplication) {
        tap(app.buttons["creator.tool.trim"])
        let handle = app.descendants(matching: .any).matching(identifier: "creator.trim.start").firstMatch
        XCTAssertTrue(handle.waitForExistence(timeout: 6))
        let from = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.25, thenDragTo: from.withOffset(CGVector(dx: 32, dy: 0)))
    }

    private func captureScreen(_ name: String, in app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func tap(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.exists || element.waitForExistence(timeout: 10), file: file, line: line)
        XCTAssertTrue(element.isHittable || element.wait(for: \.isHittable, toEqual: true, timeout: 5), file: file, line: line)
        element.tap()
    }
}
#endif
