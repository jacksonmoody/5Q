import XCTest

#if DEBUG && targetEnvironment(simulator)
@MainActor
final class DuoUITests: XCTestCase {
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
        let camera = app.buttons["ask.following.camera_friend"]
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
        try capture("Expanded video", app)
        XCTAssertGreaterThan(app.frame.width, 600)
        unmute.tap()
        try capture("Sound on", app)
        app.buttons["Comments"].firstMatch.tap()
        try capture("Comments", app)
        app.navigationBars["Comments"].buttons["Done"].tap()
        app.buttons["Details"].firstMatch.tap()
        try capture("Details", app)
        app.goBack()
        XCTAssertTrue(app.buttons["Details"].firstMatch.waitForExistence(timeout: 6))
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
