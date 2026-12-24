import XCTest
@testable import FiveQ

nonisolated final class QuestionPromptTests: XCTestCase {
    @MainActor
    func testBundledExamplesAreDistinctAndConcise() {
        let questions = QuestionPromptDeck.questions.prompts
        let followUps = QuestionPromptDeck.followUps.prompts
        XCTAssertEqual(questions.count, 100)
        XCTAssertEqual(followUps.count, 100)
        var seen = Set<String>()
        for prompt in questions + followUps {
            XCTAssertTrue(prompt.hasSuffix("?"), prompt)
            XCTAssertLessThanOrEqual(prompt.count, 60, prompt)
            XCTAssertTrue(seen.insert(prompt.lowercased().filter { $0.isLetter || $0.isNumber }).inserted, prompt)
        }
    }

    @MainActor
    func testRotationRestartsAfterCatalogShrinks() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for (followUp, key, oldCount) in [(false, "ask.questions", 1_090), (true, "ask.followUps", 118)] {
            defaults.set(Array(0..<oldCount), forKey: key + ".order")
            defaults.set(oldCount - 1, forKey: key + ".position")

            let deck = QuestionPromptDeck(isFollowUp: followUp, defaults: defaults)
            let first = deck.next()
            let order = try XCTUnwrap(defaults.array(forKey: key + ".order") as? [Int])
            XCTAssertEqual(order.sorted(), Array(deck.prompts.indices))
            XCTAssertEqual(defaults.integer(forKey: key + ".position"), 1)
            XCTAssertTrue(deck.prompts.contains(first))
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
