import Foundation

// Vendor-neutral decision primitives.
//
// A decision request is one shared `state` plus any number of independent
// questions. Each question is answered on its own: no answer is context for
// another, and the question id is for code only — adapters never put it in
// front of a model as meaning. The three primitives are the ones TypeSafe,
// OpenAI and Google all document (under different names for the yes/no one):
//
// - `choice`: pick one of a fixed set of options; a probability per option.
// - `noul`: does a condition hold; the probability of yes.
// - `score`: where does the state sit on ordered, described levels; a
//   probability per level and their weighted position.

/// One option of a Choice question.
public struct DecisionOption: Equatable, Sendable {
    /// What the answer names. Sent to the model, so it should mean something.
    public var id: String
    /// When this option applies. Optional.
    public var description: String?

    public init(_ id: String, description: String? = nil) {
        self.id = id
        self.description = description
    }
}

/// What a Noul's yes and no each mean, when the question alone is ambiguous.
public struct NoulCriteria: Equatable, Sendable {
    public var yes: String?
    public var no: String?

    public init(yes: String? = nil, no: String? = nil) {
        self.yes = yes
        self.no = no
    }
}

public enum DecisionQuestionKind: Equatable, Sendable {
    case choice(options: [DecisionOption])
    case noul(criteria: NoulCriteria?)
    /// Ordered from the low end to the high end; level `i` scores `i`.
    case score(levels: [String])

    public var typeName: String {
        switch self {
        case .choice: "choice"
        case .noul: "noul"
        case .score: "score"
        }
    }
}

public struct DecisionQuestion: Equatable, Sendable {
    /// For code: answers come back under it. `[A-Za-z0-9_-]{1,64}`.
    public var id: String
    /// The judgment, written in full — the model never sees `id`.
    public var instructions: String
    public var kind: DecisionQuestionKind

    public init(id: String, instructions: String, kind: DecisionQuestionKind) {
        self.id = id
        self.instructions = instructions
        self.kind = kind
    }

    public static func choice(_ id: String, _ instructions: String, options: [DecisionOption]) -> DecisionQuestion {
        DecisionQuestion(id: id, instructions: instructions, kind: .choice(options: options))
    }

    public static func noul(_ id: String, _ instructions: String, criteria: NoulCriteria? = nil) -> DecisionQuestion {
        DecisionQuestion(id: id, instructions: instructions, kind: .noul(criteria: criteria))
    }

    public static func score(_ id: String, _ instructions: String, levels: [String]) -> DecisionQuestion {
        DecisionQuestion(id: id, instructions: instructions, kind: .score(levels: levels))
    }
}

/// One state and the independent questions asked about it.
public struct DecisionRequest: Equatable, Sendable {
    /// The content every question refers to: a string, or JSON whose fields
    /// the instructions can name by path (`` `ticket.subject` ``).
    public var state: JSONValue
    public var questions: [DecisionQuestion]

    public init(state: JSONValue, questions: [DecisionQuestion]) {
        self.state = state
        self.questions = questions
    }

    /// The limits every adapter can honour — the intersection of what the
    /// three vendors document. Checked before anything is sent.
    public enum Limits {
        public static let maxQuestions = 400
        public static let optionRange = 2...255
        public static let levelRange = 2...10
        public static let maxIDLength = 64
    }

    public func validate() throws {
        guard !questions.isEmpty else { throw ModelCallError.invalidRequest("no questions") }
        guard questions.count <= Limits.maxQuestions else {
            throw ModelCallError.invalidRequest("more than \(Limits.maxQuestions) questions")
        }
        var ids = Set<String>()
        for question in questions {
            guard Self.isValidID(question.id) else {
                throw ModelCallError.invalidRequest("question id must match [A-Za-z0-9_-]{1,64}")
            }
            guard ids.insert(question.id).inserted else {
                throw ModelCallError.invalidRequest("duplicate question id")
            }
            guard !question.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ModelCallError.invalidRequest("empty instructions")
            }
            switch question.kind {
            case let .choice(options):
                guard Limits.optionRange.contains(options.count) else {
                    throw ModelCallError.invalidRequest("a choice needs 2 to 255 options")
                }
                var optionIDs = Set<String>()
                for option in options {
                    let trimmed = option.id.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, trimmed == option.id,
                          option.id.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
                          option.id.count <= 128
                    else {
                        throw ModelCallError.invalidRequest("invalid option id")
                    }
                    guard optionIDs.insert(option.id).inserted else {
                        throw ModelCallError.invalidRequest("duplicate option id")
                    }
                }
            case .noul:
                break
            case let .score(levels):
                guard Limits.levelRange.contains(levels.count) else {
                    throw ModelCallError.invalidRequest("a score needs 2 to 10 levels")
                }
                guard levels.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                    throw ModelCallError.invalidRequest("empty score level")
                }
            }
        }
    }

    static func isValidID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= Limits.maxIDLength else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9", "_", "-": true
            default: false
            }
        }
    }
}

public struct ChoiceAnswer: Equatable, Sendable {
    /// The option id with the highest probability.
    public var choice: String
    /// Probability per option id; sums to about 1.
    public var probabilities: [String: Double]
    /// How concentrated the distribution is, 0...1. Each vendor defines it
    /// its own way; compare it only within one provider.
    public var confidence: Double?

    public init(choice: String, probabilities: [String: Double], confidence: Double?) {
        self.choice = choice
        self.probabilities = probabilities
        self.confidence = confidence
    }
}

public struct NoulAnswer: Equatable, Sendable {
    /// Probability that the answer is yes, 0...1. Near 0.5 is "unsure".
    public var yes: Double

    public init(yes: Double) {
        self.yes = yes
    }
}

public struct ScoreAnswer: Equatable, Sendable {
    /// Probability-weighted level index; may fall between levels.
    public var score: Double
    /// Probability per level, indexed like the question's `levels`.
    public var probabilities: [Double]
    public var confidence: Double?

    public init(score: Double, probabilities: [Double], confidence: Double?) {
        self.score = score
        self.probabilities = probabilities
        self.confidence = confidence
    }

    /// The level with the highest probability.
    public var mostLikelyLevel: Int? {
        probabilities.indices.max { probabilities[$0] < probabilities[$1] }
    }

    /// `score` scaled to 0...1 by the highest level index.
    public var normalized: Double {
        probabilities.count > 1 ? score / Double(probabilities.count - 1) : 0
    }
}

public enum DecisionAnswer: Equatable, Sendable {
    case choice(ChoiceAnswer)
    case noul(NoulAnswer)
    case score(ScoreAnswer)
    /// The provider declined this question; the others may still be answered.
    case refused

    public var choiceAnswer: ChoiceAnswer? { if case let .choice(a) = self { a } else { nil } }
    public var noulAnswer: NoulAnswer? { if case let .noul(a) = self { a } else { nil } }
    public var scoreAnswer: ScoreAnswer? { if case let .score(a) = self { a } else { nil } }
}

public struct DecisionResponse: Equatable, Sendable {
    /// Keyed by question id. A question the provider did not answer is absent.
    public var answers: [String: DecisionAnswer]
    public var model: String?
    public var usage: ModelTokenUsage?
    /// `false` when the probabilities are not documented as calibrated — the
    /// generative fallback always, and any vendor that does not claim it.
    public var calibrated: Bool
    /// Set when some questions were answered and the rest were not sent
    /// because the gateway refused their requests (budget spent, privacy
    /// mode on, route changed). Those questions are absent from `answers`.
    /// Only the generative fallback, which sends one request per question,
    /// can produce a partial answer; `nil` everywhere else.
    public var skippedReason: ModelUnavailableReason?

    public init(
        answers: [String: DecisionAnswer],
        model: String? = nil,
        usage: ModelTokenUsage? = nil,
        calibrated: Bool,
        skippedReason: ModelUnavailableReason? = nil
    ) {
        self.answers = answers
        self.model = model
        self.usage = usage
        self.calibrated = calibrated
        self.skippedReason = skippedReason
    }
}

/// A provider of the three primitives.
///
/// Extension point: a new vendor is one more conforming type plus a
/// `DecisionProviderKind` case; nothing else in the layer changes.
public protocol DecisionModelAdapter: Sendable {
    var kind: DecisionProviderKind { get }
    /// Throws `ModelCallError` only. Validates the request before sending.
    func decide(_ request: DecisionRequest) async throws -> DecisionResponse
}

/// Probability arithmetic shared by adapters that have to derive what a
/// vendor does not return, and by the generative fallback.
public enum DecisionMath {
    /// Scales non-negative values to sum to 1. All-zero input becomes uniform.
    public static func normalized(_ values: [Double]) -> [Double] {
        let clean = values.map { $0.isFinite ? max(0, $0) : 0 }
        let sum = clean.reduce(0, +)
        guard sum > 0 else {
            return clean.isEmpty ? [] : Array(repeating: 1 / Double(clean.count), count: clean.count)
        }
        return clean.map { $0 / sum }
    }

    /// TypeSafe's Choice confidence: `(p_max - 1/n) / (1 - 1/n)`
    /// (https://docs.typesafe.ai/confidence.md).
    public static func choiceConfidence(_ probabilities: [Double]) -> Double {
        let n = Double(probabilities.count)
        guard n > 1, let top = probabilities.max() else { return 0 }
        return min(1, max(0, (top - 1 / n) / (1 - 1 / n)))
    }

    /// TypeSafe's Score confidence: `max(0, 1 - Σ p_i |i - m| / MAD_unif)`,
    /// where `m` is the most likely level and `MAD_unif` is an even spread's
    /// mean distance from the middle level
    /// (https://docs.typesafe.ai/confidence.md).
    public static func scoreConfidence(_ probabilities: [Double]) -> Double {
        let count = probabilities.count
        guard count > 1, let top = probabilities.indices.max(by: { probabilities[$0] < probabilities[$1] }) else {
            return 0
        }
        let spread = probabilities.enumerated().reduce(0.0) { $0 + $1.element * Double(abs($1.offset - top)) }
        let middle = Double(count - 1) / 2
        let evenSpread = (0..<count).reduce(0.0) { $0 + abs(Double($1) - middle) } / Double(count)
        guard evenSpread > 0 else { return 0 }
        return max(0, 1 - spread / evenSpread)
    }

    public static func expectedScore(_ probabilities: [Double]) -> Double {
        probabilities.enumerated().reduce(0.0) { $0 + Double($1.offset) * $1.element }
    }
}
