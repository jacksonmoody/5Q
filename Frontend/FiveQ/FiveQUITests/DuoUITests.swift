import XCTest

#if DEBUG && targetEnvironment(simulator)
@MainActor
final class DuoUITests: XCTestCase {
    func testWelcomeAcrossDisplays() throws {
        guard #available(iOS 27.1, *), let hinge = XCUIDevice.shared.hinge else {
            throw XCTSkip("Requires an iPhone Duo simulator")
        }
        let initialAngle = hinge.angle
        defer { hinge.angle = initialAngle }
        hinge.angle = 0
        let app = XCUIApplication()
        app.launchArguments = ["-fiveq-ui-tests"]
        app.launch()
        let enter = app.buttons["welcome.enter"]
        XCTAssertTrue(enter.waitForExistence(timeout: 10))
        try capture("Outer welcome", app)
        XCTAssertTrue(enter.isHittable)
        XCTAssertEqual(enter.frame.midX, app.frame.midX, accuracy: 4)
        hinge.angle = .pi
        let deadline = Date.now.addingTimeInterval(8)
        while app.frame.width < 600 && Date.now < deadline { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertGreaterThan(app.frame.width, 600)
        XCTAssertTrue(enter.wait(for: \.isHittable, toEqual: true, timeout: 8))
        try capture("Inner welcome", app)
        enter.tap()
        XCTAssertTrue(app.textFields["auth.email"].waitForExistence(timeout: 8))
    }

    func testCommentsAcrossDisplays() throws {
        guard #available(iOS 27.1, *), let hinge = XCUIDevice.shared.hinge else {
            throw XCTSkip("Requires an iPhone Duo simulator")
        }
        continueAfterFailure = false
        let initialAngle = hinge.angle
        defer { hinge.angle = initialAngle }
        hinge.angle = 0
        let app = XCUIApplication()
        app.launchArguments = ["-fiveq-social-tests"]
        app.launchEnvironment["FIVEQ_TEST_VIDEO"] = Bundle(for: Self.self)
            .url(forResource: "FiveQSample", withExtension: "mp4")?.path
        app.launch()
        let comments = app.buttons["Comments"].firstMatch
        XCTAssertTrue(comments.waitForExistence(timeout: 15))
        comments.tap()
        let draft = app.descendants(matching: .any).matching(identifier: "comments.draft").firstMatch
        let send = app.buttons["comments.send"]
        XCTAssertTrue(draft.waitForExistence(timeout: 6))
        try capture("Outer comments", app)
        let bar = app.navigationBars["Comments"]
        // The field exposes its text bounds, excluding the 16-point inner padding.
        func checkComposerAlignment() {
            let midpoint = (draft.frame.minX - 16 + send.frame.maxX) / 2
            XCTAssertEqual(midpoint, bar.frame.midX, accuracy: 6)
            XCTAssertTrue(bar.buttons["Done"].isHittable)
        }
        checkComposerAlignment()
        draft.tap()
        let message = "Where was this filmed?"
        draft.typeText(message)
        try capture("Outer reply", app)
        checkComposerAlignment()
        hinge.angle = .pi
        let deadline = Date.now.addingTimeInterval(8)
        while app.frame.width < 600 && Date.now < deadline { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertGreaterThan(app.frame.width, 600)
        XCTAssertTrue(send.wait(for: \.isHittable, toEqual: true, timeout: 8))
        try capture("Inner reply", app)
        checkComposerAlignment()
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 6))
        send.tap()
        let posted = app.descendants(matching: .any).matching(
            NSPredicate(format: "label ENDSWITH %@", "commented: \(message)")
        ).firstMatch
        XCTAssertTrue(posted.waitForExistence(timeout: 6))
        bar.buttons["Done"].tap()
        XCTAssertTrue(draft.waitForNonExistence(timeout: 6))
    }

    func testPlaybackAndNavigationAcrossDisplays() throws {
        guard #available(iOS 27.1, *), let hinge = XCUIDevice.shared.hinge else {
            throw XCTSkip("Requires an iPhone Duo simulator")
        }
        continueAfterFailure = false
        let initialAngle = hinge.angle
        defer { hinge.angle = initialAngle }
        let app = XCUIApplication()
        app.launchArguments = ["-fiveq-social-tests"]
        app.launchEnvironment["FIVEQ_TEST_VIDEO"] = Bundle(for: Self.self)
            .url(forResource: "FiveQSample", withExtension: "mp4")?.path
        hinge.angle = 0
        app.launch()
        let play = app.buttons["Unmute Video"].firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 15))
        let outside = app.frame
        try capture("Outer playback", app)
        play.tap()
        let mute = app.buttons["Mute Video"].firstMatch
        XCTAssertTrue(mute.waitForExistence(timeout: 4))
        hinge.angle = .pi
        let deadline = Date.now.addingTimeInterval(10)
        while app.frame.size == outside.size && Date.now < deadline {
            Thread.sleep(forTimeInterval: 0.25)
        }
        try capture("Inner playback", app)
        XCTAssertNotEqual(app.frame.size, outside.size)
        XCTAssertTrue(mute.waitForExistence(timeout: 6))
        mute.tap()
        let ask = app.buttons["Ask"].firstMatch
        XCTAssertTrue(ask.waitForExistence(timeout: 6))
        ask.tap()
        let camera = app.buttons["ask.compose.camera_friend"]
        XCTAssertTrue(camera.waitForExistence(timeout: 6))
        try capture("Inner Ask", app)
        camera.tap()
        let question = app.textViews["ask.question"]
        XCTAssertTrue(question.waitForExistence(timeout: 6))
        question.tap()
        let draft = "What would you film next?"
        question.typeText(draft)
        try capture("Inner compose", app)
        XCTAssertEqual(question.value as? String, draft)
        XCTAssertTrue(question.isHittable)
        hinge.angle = 0
        try capture("Outer compose", app)
        XCTAssertEqual(question.value as? String, draft)
        let send = app.buttons["ask.send"].firstMatch
        XCTAssertTrue(send.isHittable)
        send.tap()
        XCTAssertTrue(question.waitForNonExistence(timeout: 8))
        app.buttons["Me"].firstMatch.tap()
        try capture("Outer profile", app)
        hinge.angle = .pi
        Thread.sleep(forTimeInterval: 2)
        try capture("Inner profile", app)
        app.buttons["Answer"].firstMatch.tap()
        try capture("Inner questions", app)
        hinge.angle = 0
        try capture("Outer questions", app)
        XCTAssertTrue(app.buttons["answer.record"].firstMatch.exists)
    }

    func testJumpBetweenQuestionsOnUnfoldedHome() async throws {
        guard #available(iOS 27.1, *), let hinge = XCUIDevice.shared.hinge else {
            throw XCTSkip("Requires an iPhone Duo simulator")
        }
        let initialAngle = hinge.angle
        defer { hinge.angle = initialAngle }
        hinge.angle = .pi
        try await verifyQuestionJumps(unfolded: true)
    }

    func testHomePagesThroughDetailsAcrossDisplays() throws {
        guard #available(iOS 27.1, *), let hinge = XCUIDevice.shared.hinge else {
            throw XCTSkip("Requires an iPhone Duo simulator")
        }
        continueAfterFailure = false
        let initialAngle = hinge.angle
        defer { hinge.angle = initialAngle }
        hinge.angle = 0
        let app = XCUIApplication()
        app.launchArguments = ["-fiveq-social-tests", "-fiveq-paged-feed"]
        app.launchEnvironment["FIVEQ_TEST_VIDEO"] = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "FiveQSample", withExtension: "mp4")
        ).path
        app.launch()

        let first = "What makes a question worth answering?"
        let second = "What time of day do you like to film?"
        let surface = app.descendants(matching: .any).matching(identifier: "video.playback").firstMatch
        let counts = app.buttons["video.details"].firstMatch
        func verifyCompact() {
            XCTAssertTrue(counts.wait(for: \.isHittable, toEqual: true, timeout: 10))
            XCTAssertTrue(app.openingQuestionOverlay.isHittable)
            XCTAssertFalse(app.staticTexts["Questions"].firstMatch.exists)
            XCTAssertTrue(surface.wait(for: \.isHittable, toEqual: true, timeout: 8))
            XCTAssertGreaterThan(surface.frame.width, app.frame.width * 0.9)
        }
        func verifyPage(_ reelID: String, question: String, author: String) {
            let panel = app.descendants(matching: .any).matching(identifier: "feed.detail.\(reelID)").firstMatch
            let title = panel.buttons["video.question.1"].firstMatch
            XCTAssertTrue(title.wait(for: \.isHittable, toEqual: true, timeout: 8))
            XCTAssertTrue(title.label.contains(question))
            XCTAssertTrue(panel.staticTexts["Questions"].firstMatch.isHittable)
            XCTAssertTrue(app.buttons["Open \(author)'s profile"].firstMatch.isHittable)
            XCTAssertFalse(counts.exists)
            XCTAssertTrue(surface.wait(for: \.label, toEqual: "Pause video", timeout: 8))
            XCTAssertTrue(surface.isHittable)
            let frame = surface.frame
            // The app frame can remain in native portrait coordinates after
            // the inner display has rotated its window to landscape.
            let screen = app.frame
            XCTAssertGreaterThan(frame.height, min(screen.height, screen.width) * 0.9)
            XCTAssertLessThan(frame.width, max(screen.width, screen.height) * 0.5)
            XCTAssertEqual(frame.width / frame.height, 9.0 / 16.0, accuracy: 0.025)
            XCTAssertLessThanOrEqual(frame.maxX, title.frame.minX)
        }

        verifyCompact()
        let firstID = "9CB3DF4B-10AA-4711-97A8-A94F064AE95A"
        let secondID = "8E55BE01-82D2-4F01-8259-21DE66B0D87F"
        hinge.angle = .pi
        verifyPage(firstID, question: first, author: "FiveQ Member")
        try capture("Home first detail", app)
        surface.tap()
        XCTAssertTrue(surface.wait(for: \.label, toEqual: "Play video", timeout: 5))

        // Page from the questions column, then go back from the video column.
        app.swipeUp()
        verifyPage(secondID, question: second, author: "Camera Friend")
        let actions = app.buttons.matching(identifier: "Ask a Follow-Up")
        XCTAssertEqual(actions.count, 5)
        let lastAction = actions.element(boundBy: 4)
        XCTAssertTrue(lastAction.isHittable)
        XCTAssertEqual(lastAction.value as? String, "Where would you like to go next?")
        let followUp = actions.firstMatch
        XCTAssertTrue(followUp.isHittable)
        XCTAssertEqual(followUp.value as? String, second)
        try capture("Home next detail", app)
        followUp.tap()
        let composer = app.textViews["ask.question"]
        XCTAssertTrue(composer.waitForExistence(timeout: 6))
        try capture("Home follow up", app)
        app.navigationBars["Ask a Follow-Up"].buttons["Cancel"].tap()
        XCTAssertTrue(composer.waitForNonExistence(timeout: 6))
        verifyPage(secondID, question: second, author: "Camera Friend")
        surface.swipeDown()
        verifyPage(firstID, question: first, author: "FiveQ Member")
        try capture("Home previous detail", app)
        hinge.angle = 0
        verifyCompact()
        try capture("Home folded again", app)
    }

    func testWideDisplay() throws {
        guard #available(iOS 27.1, *), let hinge = XCUIDevice.shared.hinge else {
            throw XCTSkip("Requires an iPhone Duo simulator")
        }
        continueAfterFailure = false
        let initialAngle = hinge.angle
        defer { hinge.angle = initialAngle }
        hinge.angle = .pi
        let app = XCUIApplication()
        app.launchArguments = ["-fiveq-social-tests"]
        app.launchEnvironment["FIVEQ_TEST_VIDEO"] = Bundle(for: Self.self)
            .url(forResource: "FiveQSample", withExtension: "mp4")?.path
        app.launch()
        let unmute = app.buttons["Unmute Video"].firstMatch
        XCTAssertTrue(unmute.waitForExistence(timeout: 10))
        let questions = app.staticTexts["Questions"].firstMatch
        XCTAssertTrue(questions.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertFalse(app.buttons["video.details"].firstMatch.exists)
        try capture("Expanded video", app)
        XCTAssertGreaterThan(app.frame.width, 600)
        unmute.tap()
        try capture("Sound on", app)
        app.buttons["Comments"].firstMatch.tap()
        try capture("Comments", app)
        app.navigationBars["Comments"].buttons["Done"].tap()
        XCTAssertTrue(questions.wait(for: \.isHittable, toEqual: true, timeout: 6))
        try capture("Details", app)
        app.buttons["Me"].firstMatch.tap()
        try capture("Profile", app)
        app.buttons["me.editProfile"].tap()
        try capture("Profile settings", app)
    }

    private func capture(_ name: String, _ app: XCUIApplication) throws {
        Thread.sleep(forTimeInterval: 1.45)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
