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

        let signOut = app.buttons["me.signOut"]
        XCTAssertFalse(app.buttons["onboarding.signOut"].exists)
        XCTAssertFalse(signOut.exists)
        XCTAssertFalse(app.staticTexts["Create Your Profile"].exists)
        XCTAssertTrue(app.staticTexts["Your Name"].exists)
        assertAvatarPicker(in: app)
        capturePeople("SignupProfile", app)
        enter("kai_morgan", into: app.textFields["profile.handle"])
        enter("Kai Morgan", into: app.textFields["profile.displayName"])
        submit("onboarding.createProfile", in: app)
        XCTAssertTrue(app.staticTexts["People You May Know"].firstMatch.waitForExistence(timeout: 6))
        // A simulator that already has a contacts decision offers Continue.
        let skip = app.buttons["onboarding.skipContacts"]
        let skipped = skip.waitForExistence(timeout: 2)
        if skipped {
            XCTAssertTrue(app.staticTexts["Find people you know on 5Q!"].firstMatch.exists)
            XCTAssertTrue(app.buttons["contacts.find"].isHittable)
            XCTAssertEqual(app.buttons["contacts.find"].label, "Connect Contacts")
            capturePeople("Signup", app)
            skip.tap()
        } else {
            submit("onboarding.continue", in: app)
        }
        submit("onboarding.finish", in: app)
        XCTAssertTrue(app.buttons["Home"].firstMatch.waitForExistence(timeout: 5))
        let findPeople = app.buttons["home.findPeople"]
        XCTAssertTrue(findPeople.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.staticTexts["Your feed is empty"].exists)
        XCTAssertTrue(app.staticTexts["Follow more people to get the latest answers"].exists)
        capturePeople("EmptyHome", app)
        findPeople.tap()
        let invitation = app.buttons["contacts.find"]
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["Ready to ask a question?"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["Search someone's handle and follow them to get started."].exists)
        if skipped {
            XCTAssertTrue(invitation.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertEqual(invitation.label, "Connect Contacts")
            capturePeople("AfterSignup", app)
        } else {
            XCTAssertFalse(app.staticTexts["People You May Know"].exists)
        }
        app.buttons["Me"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["@kai_morgan"].waitForExistence(timeout: 5))
        XCTAssertFalse(signOut.exists)
        let emptyVideos = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS 'No Videos Yet'")
        ).firstMatch
        XCTAssertTrue(emptyVideos.waitForExistence(timeout: 5))
        XCTAssertEqual(emptyVideos.frame.midX, app.buttons["me.editProfile"].frame.midX, accuracy: 6)
        capturePeople("Me", app)

        submit("me.editProfile", in: app)
        assertAvatarPicker(in: app)
        revealSignOut(in: app)
        let save = app.buttons["profile.save"]
        XCTAssertTrue(save.isHittable)
        XCTAssertGreaterThan(signOut.frame.minY, save.frame.maxY)
        capturePeople("EditProfile", app)
        let bio = app.descendants(matching: .any).matching(identifier: "profile.bio").firstMatch
        let introduction = "Weekend hiker and coffee enthusiast."
        enter(introduction, into: bio)
        submit("profile.save", in: app)
        XCTAssertTrue(app.buttons["me.editProfile"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[introduction].waitForExistence(timeout: 5))
        XCTAssertTrue(signOut.waitForNonExistence(timeout: 5))
        submit("me.editProfile", in: app)
        revealSignOut(in: app)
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

    func testSetupWithNoContactMatches() throws {
        let app = launchAtAuthentication(emptyContacts: true)
        submit("Sign In", in: app)
        enter(accountEmail, into: app.textFields["auth.email"])
        enter(UUID().uuidString, into: app.secureTextFields["auth.password"])
        submit("auth.submit", in: app)
        assertAvatarPicker(in: app)
        app.buttons["profile.avatar.picker"].tap()
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "Close"])).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 8))
        cancel.tap()
        XCTAssertTrue(app.textFields["profile.handle"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        enter("sky_lee", into: app.textFields["profile.handle"])
        enter("Sky Lee", into: app.textFields["profile.displayName"])
        submit("onboarding.createProfile", in: app)
        let message = app.staticTexts["We didn’t find anyone from your contacts on 5Q yet."].firstMatch
        let next = app.buttons["onboarding.continue"]
        XCTAssertTrue(message.waitForExistence(timeout: 6))
        XCTAssertTrue(next.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertGreaterThanOrEqual(next.frame.minY - message.frame.maxY, 20)
        capturePeople("NoContactMatches", app)
        next.tap()
        submit("onboarding.finish", in: app)
        XCTAssertTrue(app.buttons["Home"].firstMatch.waitForExistence(timeout: 5))
    }

    private func revealSignOut(in app: XCUIApplication) {
        let signOut = app.buttons["me.signOut"]
        XCTAssertTrue(signOut.waitForExistence(timeout: 5))
        // The shorter Duo sheet can put the bottom action below the fold.
        if !signOut.isHittable {
            app.scrollViews.containing(.button, identifier: "profile.save").firstMatch.swipeUp()
        }
        XCTAssertTrue(signOut.wait(for: \.isHittable, toEqual: true, timeout: 5))
    }

    private func assertAvatarPicker(in app: XCUIApplication) {
        let avatar = app.buttons["profile.avatar.picker"]
        if !avatar.wait(for: \.isHittable, toEqual: true, timeout: 2) {
            // On Duo the system password prompt can finish appearing after sign-in.
            dismissPasswordPrompt(in: app)
            XCTAssertTrue(avatar.wait(for: \.isHittable, toEqual: true, timeout: 5))
        }
        XCTAssertLessThan(avatar.frame.width, 100)
        XCTAssertFalse(app.staticTexts["Add photo"].exists)
        XCTAssertFalse(app.staticTexts["Change photo"].exists)
        XCTAssertFalse(app.buttons["profile.avatar.remove"].exists)
    }

    private func capturePeople(_ stage: String, _ app: XCUIApplication) {
        let screen = app.screenshot()
        let attachment = XCTAttachment(screenshot: screen)
        attachment.name = stage
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func launchAtAuthentication(emptyContacts: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-people.discovery.hasAttempted", "NO", "-fiveq-ui-tests"]
        if emptyContacts { app.launchEnvironment["FIVEQ_TEST_EMPTY_CONTACT_MATCHES"] = "1" }
        app.launch()
        XCTAssertTrue(app.buttons["welcome.enter"].waitForExistence(timeout: 10))
        app.buttons["welcome.enter"].tap()
        XCTAssertTrue(app.textFields["auth.email"].waitForExistence(timeout: 5))
        return app
    }

    private func signInWithSuggestedAddress(password: String, in app: XCUIApplication) {
        XCTAssertTrue(app.buttons["auth.forgotPassword"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["auth.email"].value as? String, accountEmail)
        let field = app.secureTextFields["auth.password"]
        if !field.wait(for: \.isHittable, toEqual: true, timeout: 2) {
            // The Passwords dialog can arrive as the recovery sheet finishes closing.
            dismissPasswordPrompt(in: app)
            XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        }
        enter(password, into: field)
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
            dismissPasswordPrompt(in: app)
        }
    }

    private func dismissPasswordPrompt(in app: XCUIApplication) {
        let later = app.buttons["Not Now"].firstMatch
        let systemLater = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Not Now"].firstMatch
        if later.wait(for: \.isHittable, toEqual: true, timeout: 2) {
            later.tap()
        } else if systemLater.wait(for: \.isHittable, toEqual: true, timeout: 2) {
            systemLater.tap()
        }
    }
}
#endif
