import Foundation

@MainActor
final class QuestionPromptDeck {
    private struct Catalog: Decodable {
        let questions: [String]
        let followUps: [String]

        static func load() -> Catalog {
            guard let url = Bundle.main.url(forResource: "QuestionExamples", withExtension: "json"),
                  let data = try? Data(contentsOf: url),
                  let catalog = try? JSONDecoder().decode(Self.self, from: data),
                  !catalog.questions.isEmpty, !catalog.followUps.isEmpty else {
                return Catalog(questions: ["What made you laugh today?"], followUps: ["What happened next?"])
            }
            return catalog
        }
    }

    private static let catalog = Catalog.load()
    static let questions = QuestionPromptDeck(isFollowUp: false)
    static let followUps = QuestionPromptDeck(isFollowUp: true)

    let prompts: [String]
    private let defaults: UserDefaults
    private let key: String
    private var order: [Int]
    private var position: Int

    init(isFollowUp: Bool, defaults: UserDefaults = .standard) {
        prompts = isFollowUp ? Self.catalog.followUps : Self.catalog.questions
        self.defaults = defaults
        key = isFollowUp ? "ask.followUps" : "ask.questions"
        order = defaults.array(forKey: key + ".order") as? [Int] ?? []
        position = defaults.integer(forKey: key + ".position")
        if order.count != prompts.count || Set(order) != Set(prompts.indices) || !(0...order.count).contains(position) {
            order = []
            position = 0
        }
    }

    func next() -> String {
        if position == order.count {
            let previous = order.last
            order = prompts.indices.shuffled()
            if order.count > 1, order.first == previous {
                order.swapAt(0, 1)
            }
            defaults.set(order, forKey: key + ".order")
            position = 0
        }
        let prompt = prompts[order[position]]
        position += 1
        // Only the cursor changes between shuffles. Never save the user's question here.
        defaults.set(position, forKey: key + ".position")
        return prompt
    }
}
