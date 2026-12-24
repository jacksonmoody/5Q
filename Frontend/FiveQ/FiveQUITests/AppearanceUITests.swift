import UIKit
import XCTest

#if DEBUG && os(iOS) && targetEnvironment(simulator)
@MainActor
final class AppearanceUITests: XCTestCase {
    func testLightAndDarkAppearance() throws {
        continueAfterFailure = false
        for dark in [true, false] {
            let app = XCUIApplication()
            app.launchEnvironment["FIVEQ_TEST_APPEARANCE"] = dark ? "dark" : "light"
            app.launchArguments = ["-fiveq-ui-tests"]
            app.launch()
            try capture("Welcome", in: app, dark: dark, ready: app.buttons["welcome.enter"])
            app.buttons["welcome.enter"].tap()
            try capture("Register", in: app, dark: dark, ready: app.textFields["auth.email"])
            tap(app.buttons["Sign In"])
            let forgot = app.buttons["auth.forgotPassword"]
            try capture("SignIn", in: app, dark: dark, ready: forgot)
            tap(forgot)
            try capture("Recovery", in: app, dark: dark, ready: app.textFields["recovery.email"])

            // Override the one-time discovery preference for this launch only.
            app.launchArguments = ["-people.discovery.hasAttempted", "NO", "-fiveq-social-tests"]
            app.launchEnvironment["FIVEQ_TEST_VIDEO"] = try XCTUnwrap(
                Bundle(for: Self.self).url(forResource: "FiveQSample", withExtension: "mp4")
            ).path
            app.launch()
            try capture("Feed", in: app, dark: dark, ready: app.buttons["Unmute Video"].firstMatch)
            tap(app.buttons["Comments"].firstMatch)
            let draft = app.descendants(matching: .any).matching(identifier: "comments.draft").firstMatch
            try capture("Comments", in: app, dark: dark, ready: draft)
            XCTAssertFalse(app.buttons["comments.send"].isEnabled)
            tap(app.navigationBars["Comments"].buttons["Done"])

            tap(app.buttons["Ask"].firstMatch)
            let friend = app.buttons["ask.following.camera_friend"]
            // The contact invitation is optional and depends on the simulator’s access settings.
            XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5))
            try capture("Ask", in: app, dark: dark, ready: friend)
            tap(friend)
            try capture("Compose", in: app, dark: dark, ready: app.textViews["ask.question"])
            XCTAssertFalse(app.buttons["ask.send"].isEnabled)
            tap(app.navigationBars["Ask a Question"].buttons["Cancel"])

            tap(app.buttons["Answer"].firstMatch)
            tap(app.buttons["answer.question.6AD606D3-F175-4CE1-84DC-C3AD8F0348C1"])
            let record = app.buttons["answer.record"]
            XCTAssertTrue(record.wait(for: \.isEnabled, toEqual: true, timeout: 5))
            try capture("Answer", in: app, dark: dark, ready: record)
            tap(app.buttons["Me"].firstMatch)
            let edit = app.buttons["me.editProfile"]
            try capture("Profile", in: app, dark: dark, ready: edit)
            tap(edit)
            try capture("EditProfile", in: app, dark: dark, ready: app.textFields["profile.handle"])
            XCTAssertTrue(app.textFields["profile.displayName"].exists)
        }
    }

    private func tap(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.exists || element.waitForExistence(timeout: 6), file: file, line: line)
        XCTAssertTrue(element.isHittable || element.wait(for: \.isHittable, toEqual: true, timeout: 6),
                      file: file, line: line)
        element.tap()
    }

    private func capture(_ title: String, in app: XCUIApplication, dark: Bool, ready: XCUIElement) throws {
        let name = (dark ? "Dark-" : "Light-") + title
        XCTAssertTrue(ready.exists || ready.waitForExistence(timeout: 8), "Missing screen \(name)")
        let screen = app.screenshot()
        let shot = XCTAttachment(screenshot: screen)
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)

        // Check the actual app canvas. Video and sheets over video have no
        // predictable overall brightness, so check those via their controls.
        guard ["Welcome", "Register", "SignIn", "Ask", "Answer", "Profile"].contains(title) else { return }
        let image = try XCTUnwrap(screen.image.cgImage)
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
                                             bytesPerRow: 16, space: CGColorSpaceCreateDeviceGray(),
                                             bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let median = UnsafeBufferPointer(start: pixels, count: 256).sorted()[128]
        XCTAssertEqual(median < 128, dark, "Unexpected background on \(name)")
    }
}
#endif
