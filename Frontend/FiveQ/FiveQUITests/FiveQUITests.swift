import XCTest

#if DEBUG && targetEnvironment(simulator)
extension XCUIApplication {
    // On Duo the system Back control lives next to the side tabs, outside
    // the navigation bar. The leading-edge gesture also works without a bar.
    @MainActor
    func goBack() {
        let back = buttons["Back"].firstMatch
        if back.isHittable {
            back.tap()
        } else {
            let edge = coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
            edge.press(forDuration: 0.05, thenDragTo: coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)))
        }
    }
}

@MainActor
final class FiveQUITests: XCTestCase {
    private let accountEmail = "review@example.com"

    func testRegistrationAndConfirmation() throws {
        let app = launchAtAuthentication()
        let password = "Aa1!" + UUID().uuidString.prefix(12)
        enter(accountEmail, into: app.textFields["auth.email"])
        enter(password, into: app.secureTextFields["auth.password"])
        submit("auth.submit", in: app)

        let code = app.textFields["confirmation.code"]
        XCTAssertTrue(code.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["confirmation.submit"].isEnabled)
        enter("012345", into: code)
        submit("confirmation.submit", in: app)
        signInWithSuggestedAddress(password: password, in: app)

        enter("kai_morgan", into: app.textFields["profile.handle"])
        enter("Kai Morgan", into: app.textFields["profile.displayName"])
        submit("onboarding.createProfile", in: app)
        XCTAssertTrue(app.staticTexts["People You May Know"].firstMatch.waitForExistence(timeout: 6))
        // A simulator that already has a contacts decision offers Continue.
        let skip = app.buttons["onboarding.skipContacts"]
        if skip.waitForExistence(timeout: 2) {
            XCTAssertTrue(app.staticTexts["Find people you know on 5Q!"].firstMatch.exists)
            XCTAssertTrue(app.buttons["contacts.find"].isHittable)
            skip.tap()
        } else {
            submit("onboarding.continue", in: app)
        }
        submit("onboarding.finish", in: app)
        XCTAssertTrue(app.buttons["Home"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Me"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["@kai_morgan"].waitForExistence(timeout: 5))

        submit("me.editProfile", in: app)
        let bio = app.descendants(matching: .any).matching(identifier: "profile.bio").firstMatch
        let introduction = "Weekend hiker and coffee enthusiast."
        enter(introduction, into: bio)
        submit("profile.save", in: app)
        XCTAssertTrue(app.buttons["me.editProfile"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[introduction].waitForExistence(timeout: 5))
        submit("me.signOut", in: app)
        XCTAssertTrue(app.buttons["welcome.enter"].waitForExistence(timeout: 5))
    }

    func testPasswordRecovery() throws {
        let app = launchAtAuthentication()
        let password = "Bb2!" + UUID().uuidString.prefix(12)
        submit("Sign In", in: app)
        submit("auth.forgotPassword", in: app)
        enter(accountEmail, into: app.textFields["recovery.email"])
        submit("recovery.send", in: app)
        enter("012345", into: app.textFields["recovery.code"])
        XCTAssertFalse(app.buttons["recovery.submit"].isEnabled)
        enter(password, into: app.secureTextFields["recovery.password"])
        submit("recovery.submit", in: app)
        XCTAssertTrue(app.secureTextFields["recovery.password"].waitForNonExistence(timeout: 5))
        signInWithSuggestedAddress(password: password, in: app)
    }

    private func launchAtAuthentication() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-fiveq-ui-tests"]
        app.launch()
        XCTAssertTrue(app.buttons["welcome.enter"].waitForExistence(timeout: 10))
        app.buttons["welcome.enter"].tap()
        XCTAssertTrue(app.textFields["auth.email"].waitForExistence(timeout: 5))
        return app
    }

    private func signInWithSuggestedAddress(password: String, in app: XCUIApplication) {
        XCTAssertTrue(app.buttons["auth.forgotPassword"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["auth.email"].value as? String, accountEmail)
        XCTAssertTrue(app.secureTextFields["auth.password"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        enter(password, into: app.secureTextFields["auth.password"])
        submit("auth.submit", in: app)
        XCTAssertTrue(app.textFields["profile.handle"].waitForExistence(timeout: 5))
    }

    private func enter(_ value: String, into element: XCUIElement) {
        XCTAssertTrue(element.exists || element.waitForExistence(timeout: 5))
        element.tap()
        element.typeText(value)
    }

    private func submit(_ identifier: String, in app: XCUIApplication) {
        let button = app.buttons[identifier]
        XCTAssertTrue(button.exists || button.waitForExistence(timeout: 5), "Missing \(identifier)")
        XCTAssertTrue(button.isEnabled || button.wait(for: \.isEnabled, toEqual: true, timeout: 5), "Disabled \(identifier)")
        if !button.isHittable {
            app.swipeUp()
        }
        button.tap()
        if ["auth.submit", "recovery.submit"].contains(identifier) {
            let later = app.buttons["Not Now"].firstMatch
            if later.waitForExistence(timeout: 2) {
                later.tap()
            } else {
                let systemLater = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Not Now"].firstMatch
                if systemLater.exists { systemLater.tap() }
            }
        }
    }
}
#endif
