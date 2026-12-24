import XCTest
@testable import FiveQ

nonisolated final class QuestionPromptTests: XCTestCase {
    @MainActor
    func testBundledExamplesAreDistinctAndConcise() {
        let questions = QuestionPromptDeck.questions.prompts
        let followUps = QuestionPromptDeck.followUps.prompts
        XCTAssertGreaterThanOrEqual(questions.count, 1_000)
        XCTAssertGreaterThanOrEqual(followUps.count, 100)
        var seen = Set<String>()
        for prompt in questions + followUps {
            XCTAssertTrue(prompt.hasSuffix("?"), prompt)
            XCTAssertLessThanOrEqual(prompt.count, 60, prompt)
            XCTAssertTrue(seen.insert(prompt.lowercased().filter { $0.isLetter || $0.isNumber }).inserted, prompt)
        }
    }

    @MainActor
    func testRotationResumesAndUsesEveryPromptBeforeRepeating() throws {
        for followUp in [false, true] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            var deck = QuestionPromptDeck(isFollowUp: followUp, defaults: defaults)
            var shown = [deck.next()]
            _ = QuestionPromptDeck(isFollowUp: !followUp, defaults: defaults).next()
            deck = QuestionPromptDeck(isFollowUp: followUp, defaults: defaults)
            for _ in 1..<deck.prompts.count { shown.append(deck.next()) }
            XCTAssertEqual(Set(shown), Set(deck.prompts))
            let reopened = QuestionPromptDeck(isFollowUp: followUp, defaults: defaults)
            XCTAssertNotEqual(shown.last, reopened.next())
        }
    }
}
