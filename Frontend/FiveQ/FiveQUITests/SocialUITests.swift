import XCTest
import UIKit

#if DEBUG && targetEnvironment(simulator)
@MainActor
extension XCUIApplication {
    var openingQuestionOverlay: XCUIElement {
        questionOverlay("What makes a question worth answering?", from: "@camera_friend")
    }

    var secondQuestionOverlay: XCUIElement {
        questionOverlay("Where did you film this?", from: "@noah")
    }

    private func questionOverlay(_ text: String, from handle: String) -> XCUIElement {
        descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@ AND label CONTAINS %@",
            "video.currentQuestion", text, handle
        )).firstMatch
    }
}

@MainActor
extension XCTestCase {
    func verifyQuestionJumps(unfolded: Bool) async throws {
        continueAfterFailure = false
        let movie = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: movie) }
        try await VideoFixture.makeLoopedVideo(at: movie, seconds: 24)
        let app = XCUIApplication()
        app.launchArguments = ["-fiveq-social-tests", "-fiveq-multiple-questions"]
        app.launchEnvironment["FIVEQ_TEST_VIDEO"] = movie.path
        app.launch()

        let stats = app.buttons["video.details"].firstMatch
        if !unfolded {
            XCTAssertTrue(stats.wait(for: \.isHittable, toEqual: true, timeout: 10))
            stats.tap()
        }
        XCTAssertTrue(app.staticTexts["Questions"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(stats.waitForNonExistence(timeout: 4))
        let surface = app.descendants(matching: .any).matching(identifier: "video.playback").firstMatch
        XCTAssertTrue(surface.wait(for: \.label, toEqual: "Pause video", timeout: 8))
        XCTAssertTrue(app.openingQuestionOverlay.waitForExistence(timeout: 3))
        surface.tap()
        XCTAssertTrue(surface.wait(for: \.label, toEqual: "Play video", timeout: 4))
        let originalTop = surface.frame.minY

        func jump(to number: Int, expecting overlay: XCUIElement, playback: String) {
            let question = app.buttons["video.question.\(number)"].firstMatch
            if !unfolded && (!question.exists || !question.isHittable) { app.swipeUp() }
            XCTAssertTrue(question.wait(for: \.isHittable, toEqual: true, timeout: 4))
            question.tap()
            XCTAssertTrue(overlay.waitForExistence(timeout: 4), "The on-video question and asker should both change")
            let previous = number == 2 ? app.openingQuestionOverlay : app.secondQuestionOverlay
            XCTAssertTrue(previous.waitForNonExistence(timeout: 2))
            XCTAssertEqual(surface.label, playback)
            XCTAssertTrue(surface.frame.intersects(overlay.frame))
            XCTAssertEqual(surface.frame.minY, originalTop, accuracy: 4, "The player should be back in view")
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "Playback after tapping question \(number)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        // Pausing rules out a natural advance to the second question at 15s.
        jump(to: 2, expecting: app.secondQuestionOverlay, playback: "Play video")
        surface.tap()
        XCTAssertTrue(surface.wait(for: \.label, toEqual: "Pause video", timeout: 4))
        jump(to: 1, expecting: app.openingQuestionOverlay, playback: "Pause video")
    }
}

@MainActor
final class SocialUITests: XCTestCase {
    private func launch(discoveryAttempted: Bool = false, movie: URL? = nil) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-people.discovery.hasAttempted", discoveryAttempted ? "YES" : "NO", "-fiveq-social-tests"]
        if movie != nil { app.launchArguments.append("-fiveq-multiple-questions") }
        app.launchEnvironment["FIVEQ_TEST_VIDEO"] = movie?.path ?? Bundle(for: Self.self)
            .url(forResource: "FiveQSample", withExtension: "mp4")?.path
        app.launch()
        XCTAssertTrue(app.buttons["Ask"].firstMatch.waitForExistence(timeout: 10))
        return app
    }

    private func tap(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.exists || element.waitForExistence(timeout: 6), file: file, line: line)
        XCTAssertTrue(element.isEnabled || element.wait(for: \.isEnabled, toEqual: true, timeout: 5), file: file, line: line)
        element.tap()
    }

    func testJumpBetweenQuestionsInVideoDetails() async throws {
        if #available(iOS 27.1, *), let hinge = XCUIDevice.shared.hinge {
            let initialAngle = hinge.angle
            defer { hinge.angle = initialAngle }
            hinge.angle = 0
            try await verifyQuestionJumps(unfolded: false)
        } else {
            try await verifyQuestionJumps(unfolded: false)
        }
    }

    func testPlaybackAndDetailsFromFeedAndProfile() async throws {
        let movie = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: movie) }
        try await VideoFixture.makeLoopedVideo(at: movie, seconds: 24)
        if #available(iOS 27.1, *), let hinge = XCUIDevice.shared.hinge {
            let initialAngle = hinge.angle
            defer { hinge.angle = initialAngle }
            hinge.angle = 0
            try verifyPublishedVideo(movie: movie, unfold: {
                hinge.angle = .pi
            })
        } else {
            try verifyPublishedVideo(movie: movie)
        }
    }

    private func verifyPublishedVideo(movie: URL, unfold: (() -> Void)? = nil) throws {
        let app = launch(movie: movie)
        let surface = app.descendants(matching: .any).matching(identifier: "video.playback").firstMatch
        let stats = app.buttons["video.details"].firstMatch
        let questions = app.staticTexts["Questions"].firstMatch
        func verifyTap(_ name: String) {
            XCTAssertTrue(surface.waitForExistence(timeout: 8))
            if surface.label == "Play video" { surface.tap() }
            XCTAssertTrue(surface.wait(for: \.label, toEqual: "Pause video", timeout: 4))
            surface.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.43)).tap()
            XCTAssertTrue(surface.wait(for: \.label, toEqual: "Play video", timeout: 4))
            XCTAssertFalse(app.buttons["Details"].exists)
            XCTAssertFalse(app.buttons["AirPlay"].exists)
            XCTAssertTrue(stats.isHittable)
            XCTAssertGreaterThanOrEqual(stats.frame.height, 44)
            captureLayout(name, app)
            surface.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.43)).tap()
            XCTAssertTrue(surface.wait(for: \.label, toEqual: "Pause video", timeout: 4))
        }

        verifyTap("Home paused")
        XCTAssertTrue(app.secondQuestionOverlay.waitForExistence(timeout: 22))
        captureLayout("Home second question", app)
        let opening = app.openingQuestionOverlay
        XCTAssertTrue(opening.waitForExistence(timeout: 20), "The video must loop back to the first question")
        XCTAssertEqual(surface.label, "Pause video")
        XCTAssertTrue(app.buttons["Unmute Video"].firstMatch.isHittable)
        captureLayout("Home after loop", app)
        tap(app.buttons["Like Video"].firstMatch)
        XCTAssertEqual(app.buttons["Unlike Video"].firstMatch.value as? String, "13")
        stats.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.5)).tap()
        XCTAssertTrue(questions.waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["Unlike Video"].firstMatch.waitForExistence(timeout: 5))
        captureLayout("Home details", app)
        tap(app.buttons["Me"].firstMatch)
        tap(app.buttons["What makes a question worth answering?"].firstMatch)
        let close = app.buttons["Close video"]
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 6))
        verifyTap("Profile paused")
        tap(app.buttons["Unlike Video"].firstMatch)
        XCTAssertEqual(app.buttons["Like Video"].firstMatch.value as? String, "12")
        if let unfold {
            unfold()
            let deadline = Date.now.addingTimeInterval(8)
            while app.frame.width < 600 && Date.now < deadline { Thread.sleep(forTimeInterval: 0.2) }
            XCTAssertGreaterThan(app.frame.width, 600)
            XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 5))
        }
        captureLayout("Profile playback", app)
        stats.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5)).tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertTrue(questions.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Like Video"].firstMatch.isHittable)
        captureLayout("Profile details", app)
        app.goBack()
        XCTAssertTrue(app.buttons["me.editProfile"].waitForExistence(timeout: 6))
    }

    func testOpeningVideoAndQuestionLinks() throws {
        let app = launch()
        let video = try XCTUnwrap(URL(string: "fiveq://reels/9cb3df4b-10aa-4711-97a8-a94f064ae95a"))
        app.open(video)
        XCTAssertTrue(app.staticTexts["Questions"].firstMatch.waitForExistence(timeout: 8))
        for label in ["Like Video", "Comments", "Share Video", "Unmute Video"] {
            let action = app.buttons[label].firstMatch
            XCTAssertTrue(action.wait(for: \.isHittable, toEqual: true, timeout: 6), "\(label) requires scrolling")
        }
        captureLayout("Video", app)
        app.swipeUp()
        let questionButton = app.buttons["video.question.1"].firstMatch
        XCTAssertTrue(questionButton.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertTrue(questionButton.label.contains("What makes a question worth answering?"))

        let question = try XCTUnwrap(URL(string: "fiveq://questions/6ad606d3-f175-4ce1-84dc-c3ad8f0348c1"))
        app.open(question)
        let record = app.buttons["answer.record"]
        XCTAssertTrue(record.waitForExistence(timeout: 8))
        XCTAssertTrue(record.wait(for: \.isEnabled, toEqual: true, timeout: 5))
    }

    func testCompletedDiscoveryStaysHiddenInAsk() {
        let app = launch(discoveryAttempted: true)
        tap(app.buttons["Ask"].firstMatch)
        XCTAssertTrue(app.buttons["ask.following.camera_friend"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.staticTexts["Who will you ask?"].exists)
        XCTAssertFalse(app.staticTexts["Ready to ask a question?"].exists)
        XCTAssertFalse(app.staticTexts["Search someone's handle and follow them to get started."].exists)
        XCTAssertFalse(app.buttons["contacts.find"].exists)
        XCTAssertFalse(app.staticTexts["People You May Know"].exists)
        let screen = app.screenshot()
        let attachment = XCTAttachment(screenshot: screen)
        attachment.name = "AfterDiscovery"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testFollowingProfileAndAskButton() {
        let app = launch()
        tap(app.buttons["Ask"].firstMatch)
        tap(app.buttons["ask.following.camera_friend"])
        let profileAsk = app.buttons["profile.ask"]
        XCTAssertTrue(profileAsk.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertFalse(app.textViews["ask.question"].exists)
        app.goBack()

        let compose = app.buttons["ask.compose.camera_friend"]
        XCTAssertTrue(compose.wait(for: \.isHittable, toEqual: true, timeout: 6))
        compose.tap()
        let question = app.textViews["ask.question"]
        XCTAssertTrue(question.waitForExistence(timeout: 6))
        tap(app.navigationBars["Ask a Question"].buttons["Cancel"])
        XCTAssertTrue(question.waitForNonExistence(timeout: 6))
        XCTAssertTrue(compose.wait(for: \.isHittable, toEqual: true, timeout: 6))
    }

    func testSearchAndAsk() {
        let app = launch()
        tap(app.buttons["Ask"].firstMatch)
        let following = app.buttons["ask.following.camera_friend"]
        XCTAssertTrue(following.waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["contacts.find"].exists)
        XCTAssertFalse(app.staticTexts["Ready to ask a question?"].exists)
        let search = app.searchFields.firstMatch
        tap(search)
        search.typeText("@camera")
        XCTAssertEqual(search.value as? String, "@camera")
        tap(app.buttons["ask.result.camera_friend"])
        let profileAsk = app.buttons["profile.ask"]
        tap(profileAsk)
        let question = app.textViews["ask.question"]
        tap(question)
        let send = app.navigationBars["Ask a Question"].buttons["ask.send"]
        XCTAssertFalse(send.isEnabled)
        question.typeText("What was the first film you made?")
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        XCTAssertTrue(send.wait(for: \.isHittable, toEqual: true, timeout: 5))
        send.tap()
        XCTAssertTrue(question.waitForNonExistence(timeout: 6))
        XCTAssertTrue(profileAsk.wait(for: \.isHittable, toEqual: true, timeout: 6))
        app.goBack()
        XCTAssertTrue(app.buttons["ask.result.camera_friend"].waitForExistence(timeout: 6))
    }

    func testQuestionExamplesRotateUntilTypingAndRestartWhenCleared() throws {
        let app = launch()
        tap(app.buttons["Ask"].firstMatch)
        tap(app.buttons["ask.compose.camera_friend"])
        let question = app.textViews["ask.question"]
        XCTAssertTrue(question.waitForExistence(timeout: 6))
        let send = app.buttons["ask.send"]

        // Examples stay hidden from VoiceOver. Compare the rendered field past
        // the blinking caret and the short text we enter below.
        func exampleRegion() throws -> [UInt8] {
            let size = question.frame.size
            let image = try XCTUnwrap(question.screenshot().image.cgImage)
            let scale = CGFloat(image.width) / size.width
            let region = CGRect(x: 85 * scale, y: 0, width: (size.width - 105) * scale, height: 42 * scale)
            let crop = try XCTUnwrap(image.cropping(to: region))
            let buffer = try XCTUnwrap(CGContext(data: nil, width: 170, height: 42, bitsPerComponent: 8,
                                                 bytesPerRow: 170, space: CGColorSpaceCreateDeviceGray(),
                                                 bitmapInfo: CGImageAlphaInfo.none.rawValue))
            buffer.draw(crop, in: CGRect(x: 0, y: 0, width: 170, height: 42))
            let pixels = try XCTUnwrap(buffer.data).assumingMemoryBound(to: UInt8.self)
            return Array(UnsafeBufferPointer(start: pixels, count: 170 * 42))
        }
        func changedPixels(since initial: [UInt8]) throws -> Int {
            zip(initial, try exampleRegion()).filter { abs(Int($0) - Int($1)) > 32 }.count
        }

        func checkRotation() throws {
            let first = try exampleRegion()
            Thread.sleep(forTimeInterval: 3.6)
            XCTAssertGreaterThan(try changedPixels(since: first), 50)
            XCTAssertEqual(question.label, "Question")
            XCTAssertFalse(send.isEnabled)
        }

        try checkRotation()
        let draft = "Why"
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists, keyboard.keys["W"].exists, keyboard.keys["W"].isHittable {
            for key in draft { keyboard.keys[String(key)].tap() }
        } else {
            question.typeText(draft)
        }
        let typing = try exampleRegion()
        Thread.sleep(forTimeInterval: 3.6)
        XCTAssertLessThan(try changedPixels(since: typing), 10)
        XCTAssertEqual(question.value as? String, draft)
        XCTAssertTrue(send.isEnabled)
        if keyboard.exists, keyboard.keys["delete"].exists, keyboard.keys["delete"].isHittable {
            for _ in draft { keyboard.keys["delete"].tap() }
        } else {
            question.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: draft.count))
        }
        try checkRotation()
    }

    func testSelectAndDeclineQuestion() {
        let app = launch()
        tap(app.buttons["Answer"].firstMatch)
        let question = app.buttons["answer.question.6AD606D3-F175-4CE1-84DC-C3AD8F0348C1"]
        XCTAssertTrue(question.waitForExistence(timeout: 6))
        let logo = app.navigationBars.images["5Q"].firstMatch
        XCTAssertTrue(logo.exists)
        captureLayout("Answer", app)
        let record = app.buttons["answer.record"]
        XCTAssertFalse(record.isEnabled)
        tap(question)
        XCTAssertTrue(record.isEnabled)
        tap(question)
        XCTAssertFalse(record.isEnabled)
        question.swipeLeft()
        let decline = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Decline'")).firstMatch
        if decline.waitForExistence(timeout: 1) { decline.tap() }
        XCTAssertTrue(question.waitForNonExistence(timeout: 6))
        let empty = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS 'No Questions Waiting'")
        ).firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 6))
        let share = app.buttons["answer.shareProfile"]
        XCTAssertTrue(share.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(share.isEnabled)
        XCTAssertTrue(record.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Build Your Next Video"].exists)
        XCTAssertTrue(logo.exists)
        captureLayout("EmptyAnswer", app)
        share.tap()
        dismissShareSheet(in: app, returningTo: share, compact: true)
    }

    private func captureLayout(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testEmptyConnections() {
        let app = launch()
        tap(app.buttons["Me"].firstMatch)
        tap(app.buttons["profile.metric.followers"])
        XCTAssertTrue(app.staticTexts["No followers yet"].waitForExistence(timeout: 6))
        captureLayout("EmptyFollowers", app)
        app.goBack()
        tap(app.buttons["profile.metric.following"])
        tap(app.buttons["connections.camera_friend"])
        tap(app.buttons["profile.metric.following"])
        XCTAssertTrue(app.staticTexts["Not following anyone yet"].waitForExistence(timeout: 6))
        captureLayout("EmptyFollowing", app)
    }

    func testConnectionsAndFollow() {
        let app = launch()
        tap(app.buttons["Me"].firstMatch)
        tap(app.buttons["profile.metric.following"])
        let friend = app.buttons["connections.camera_friend"]
        XCTAssertTrue(friend.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertEqual(friend.label, "Camera Friend, @camera_friend")
        captureLayout("Following", app)
        friend.tap()
        let ask = app.buttons["profile.ask"]
        XCTAssertTrue(ask.waitForExistence(timeout: 6))
        tap(app.buttons["profile.unfollow"])
        XCTAssertTrue(ask.waitForNonExistence(timeout: 6))
        tap(app.buttons["profile.follow"])
        tap(ask)
        XCTAssertTrue(app.textViews["ask.question"].waitForExistence(timeout: 6))
        tap(app.navigationBars["Ask a Question"].buttons["Cancel"])
        XCTAssertTrue(app.textViews["ask.question"].waitForNonExistence(timeout: 6))
        tap(app.buttons["profile.metric.followers"])
        let member = app.buttons["connections.fiveq_member"]
        XCTAssertTrue(member.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertEqual(member.label, "FiveQ Member, @fiveq_member")
        captureLayout("Followers", app)
        member.tap()
        XCTAssertTrue(app.navigationBars["@fiveq_member"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["profile.follow"].exists)
        XCTAssertFalse(ask.exists)
    }

    func testMuteAndUnmute() {
        let app = launch()
        let unmute = app.buttons.matching(identifier: "Unmute Video").firstMatch
        tap(unmute)
        tap(app.buttons.matching(identifier: "Mute Video").firstMatch)
        XCTAssertTrue(unmute.waitForExistence(timeout: 6))
    }

    func testLikeAndComment() {
        let app = launch()
        let like = app.buttons.matching(identifier: "Like Video").firstMatch
        let comments = app.buttons.matching(identifier: "Comments").firstMatch
        tap(like)
        tap(app.buttons.matching(identifier: "Unlike Video").firstMatch)
        XCTAssertTrue(like.waitForExistence(timeout: 6))
        tap(comments)
        let draft = app.descendants(matching: .any).matching(identifier: "comments.draft").firstMatch
        tap(draft)
        let post = app.buttons["comments.send"]
        XCTAssertFalse(post.isEnabled)
        let comment = "How did you choose this shot?"
        draft.typeText(comment)
        XCTAssertTrue(post.isEnabled)
        tap(post)
        let posted = app.descendants(matching: .any).matching(
            NSPredicate(format: "label ENDSWITH %@", "commented: \(comment)")
        ).firstMatch
        XCTAssertTrue(posted.waitForExistence(timeout: 6))
        XCTAssertFalse(post.isEnabled)
        tap(app.navigationBars["Comments"].buttons["Done"])
        XCTAssertTrue(draft.waitForNonExistence(timeout: 6))
        tap(comments)
        XCTAssertTrue(posted.waitForExistence(timeout: 6))
        tap(app.navigationBars["Comments"].buttons["Done"])
    }

    func testOpenAndDismissShareSheet() {
        let app = launch()
        let share = app.buttons.matching(identifier: "Share Video").firstMatch
        tap(share)
        dismissShareSheet(in: app, returningTo: share)
    }

    private func dismissShareSheet(in app: XCUIApplication, returningTo share: XCUIElement, compact: Bool = false) {
        let copy = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == 'Copy' OR label == 'Copy Link'")
        ).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 6))
        if #available(iOS 27.1, *), XCUIDevice.shared.hinge != nil {
            add(XCTAttachment(screenshot: app.screenshot()))
        }
        let close = app.buttons.matching(
            NSPredicate(format: "label IN %@", ["Close", "Cancel", "Dismiss"])
        ).firstMatch
        if close.wait(for: \.isHittable, toEqual: true, timeout: 2) {
            close.tap()
        } else if compact {
            // Dismiss the compact profile share sheet by tapping the dimmed area.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        } else {
            // iOS 26 can expose the activity view without an XCUIElementTypeSheet.
            // Start the dismissal gesture inside the visible share actions.
            copy.swipeDown()
        }
        XCTAssertTrue(copy.waitForNonExistence(timeout: 6))
        XCTAssertTrue(share.wait(for: \.isHittable, toEqual: true, timeout: 6))
    }
}
#endif
