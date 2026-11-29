import Foundation

/// The HTTP half every vendor decision adapter shares: a validated base URL,
/// a model id, a key, and a bounded, timed transport.
public struct DecisionHTTPEndpoint: Sendable {
    public let baseURL: URL
    public let modelID: String
    let apiKey: String
    let transport: ModelHTTPTransport
    let timeout: TimeInterval
    let maxResponseBytes: Int

    public init(
        baseURL: String,
        modelID: String,
        apiKey: String,
        transport: ModelHTTPTransport,
        timeout: TimeInterval,
        maxResponseBytes: Int = ModelResponseLimit.maxBytes
    ) throws {
        guard let url = try? ModelEndpointURLPolicy.validatedBaseURL(baseURL) else {
            throw ModelCallError.invalidRequest("base URL is not allowed")
        }
        let model = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw ModelCallError.invalidRequest("model id is empty") }
        self.baseURL = url
        self.modelID = model
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.transport = transport
        self.timeout = timeout
        self.maxResponseBytes = maxResponseBytes
    }

    func post(path: String, headers: [String: String], body: JSONValue) async throws -> JSONValue {
        let url = try HTTPGenerativeModelClient.endpointURL(baseURL, path)
        var allHeaders = ModelWireJSON.jsonHeaders
        allHeaders.merge(headers) { _, new in new }
        let request = ModelHTTPRequest(url: url, method: "POST", headers: allHeaders, body: try ModelWireJSON.encode(body))
        let response = try await transport.send(request, timeout: timeout, maxResponseBytes: maxResponseBytes)
        guard (200..<300).contains(response.status) else {
            throw ModelHTTPErrorMapper.error(for: response)
        }
        return try ModelWireJSON.decode(response.body)
    }
}

// MARK: - TypeSafe (Jev)

/// TypeSafe System One — `POST {base}/v1/systemone`, `Authorization: Bearer`.
///
/// Mapped from the OpenAPI document embedded in https://docs.typesafe.ai/api.md
/// (`SystemOneRequest` / `SystemOneResponse`): questions are an object keyed by
/// the caller's names, each `{type, instructions, criteria}`; a Choice's
/// criteria is `{option: description|null}`, a Score's is an ordered array, a
/// Noul's is `{"true": …, "false": …}`. Answers come back under the same names
/// with `choice`/`confidence`/`probabilities`, `noul`, or
/// `score`/`confidence`/`legend`/`probabilities` (keyed `"0"`, `"1"`, …).
public struct TypeSafeDecisionAdapter: DecisionModelAdapter {
    public let kind: DecisionProviderKind = .typeSafe
    public let endpoint: DecisionHTTPEndpoint

    public init(endpoint: DecisionHTTPEndpoint) {
        self.endpoint = endpoint
    }

    public func decide(_ request: DecisionRequest) async throws -> DecisionResponse {
        try request.validate()
        let json = try await endpoint.post(
            path: "/v1/systemone",
            headers: Self.authHeaders(apiKey: endpoint.apiKey),
            body: Self.body(model: endpoint.modelID, request: request)
        )
        return try Self.parse(json, request: request)
    }

    static func authHeaders(apiKey: String) -> [String: String] {
        apiKey.isEmpty ? [:] : ["Authorization": "Bearer \(apiKey)"]
    }

    public static func body(model: String, request: DecisionRequest) -> JSONValue {
        var questions: [String: JSONValue] = [:]
        for question in request.questions {
            var object: [String: JSONValue] = [
                "type": .string(question.kind.typeName),
                "instructions": .string(question.instructions),
            ]
            switch question.kind {
            case let .choice(options):
                object["criteria"] = .object(Dictionary(uniqueKeysWithValues: options.map {
                    ($0.id, $0.description.map(JSONValue.string) ?? .null)
                }))
            case let .noul(criteria):
                if let criteria, criteria.yes != nil || criteria.no != nil {
                    var c: [String: JSONValue] = [:]
                    if let yes = criteria.yes { c["true"] = .string(yes) }
                    if let no = criteria.no { c["false"] = .string(no) }
                    object["criteria"] = .object(c)
                }
            case let .score(levels):
                object["criteria"] = .array(levels.map(JSONValue.string))
            }
            questions[question.id] = .object(object)
        }
        return .object([
            "model": .string(model),
            "state": request.state,
            "questions": .object(questions),
        ])
    }

    public static func parse(_ json: JSONValue, request: DecisionRequest) throws -> DecisionResponse {
        guard let answers = json["answers"]?.objectValue else { throw ModelCallError.invalidResponse }
        var result: [String: DecisionAnswer] = [:]
        for question in request.questions {
            guard let answer = answers[question.id] else { continue }
            result[question.id] = try parseKeyedAnswer(answer, question: question, noulKey: "noul")
        }
        return DecisionResponse(
            answers: result,
            model: json["model"]?.stringValue,
            usage: usage(in: json),
            calibrated: DecisionProviderKind.typeSafe.isCalibrated
        )
    }

    /// `usage.input_tokens` / `usage.output_tokens`.
    public static func usage(in json: JSONValue) -> ModelTokenUsage? {
        ModelWireJSON.usage(input: json["usage"]?["input_tokens"], output: json["usage"]?["output_tokens"])
    }

    /// TypeSafe and Gemini share an answer shape: probabilities as objects
    /// keyed by option id or level index. Shared here so the two parsers
    /// cannot drift on the edge cases.
    static func parseKeyedAnswer(_ answer: JSONValue, question: DecisionQuestion, noulKey: String) throws -> DecisionAnswer {
        let type = answer["type"]?.stringValue
        switch question.kind {
        case let .choice(options):
            guard type == "choice",
                  let choice = answer["choice"]?.stringValue,
                  let raw = answer["probabilities"]?.objectValue,
                  options.contains(where: { $0.id == choice })
            else { throw ModelCallError.invalidResponse }
            var probabilities: [String: Double] = [:]
            for option in options {
                probabilities[option.id] = raw[option.id]?.doubleValue ?? 0
            }
            return .choice(ChoiceAnswer(
                choice: choice,
                probabilities: probabilities,
                confidence: answer["confidence"]?.doubleValue
            ))
        case .noul:
            guard type == "noul", let yes = answer[noulKey]?.doubleValue else { throw ModelCallError.invalidResponse }
            return .noul(NoulAnswer(yes: min(1, max(0, yes))))
        case let .score(levels):
            guard type == "score",
                  let score = answer["score"]?.doubleValue,
                  let raw = answer["probabilities"]?.objectValue
            else { throw ModelCallError.invalidResponse }
            let probabilities = levels.indices.map { raw[String($0)]?.doubleValue ?? 0 }
            return .score(ScoreAnswer(
                score: score,
                probabilities: probabilities,
                confidence: answer["confidence"]?.doubleValue
            ))
        }
    }
}

// MARK: - OpenAI Decisions

/// OpenAI Decisions — `POST {base}/decisions` with the base URL carrying
/// `/v1`, `Authorization: Bearer`.
///
/// Mapped from https://developers.openai.com/api/reference/resources/decisions/methods/create.md
/// and https://developers.openai.com/api/docs/guides/decisions.md: `questions`
/// is an array of `predicate` (yes/no, no criteria field), `choice`
/// (`choices: [{value, description}]`, 2–255) and `score`
/// (`levels: [{label, description}]`, 2–10), each with an optional `name`.
/// Answers come back in order with the same `name`: `probability`,
/// `choice`/`confidence`/`probabilities: [{value, probability}]`, or
/// `score`/`confidence`/`probabilities: [{value, label, probability}]`; any
/// question may come back `{"type": "refusal"}`.
public struct OpenAIDecisionsAdapter: DecisionModelAdapter {
    public let kind: DecisionProviderKind = .openAIDecisions
    public let endpoint: DecisionHTTPEndpoint

    public init(endpoint: DecisionHTTPEndpoint) {
        self.endpoint = endpoint
    }

    public func decide(_ request: DecisionRequest) async throws -> DecisionResponse {
        try request.validate()
        let json = try await endpoint.post(
            path: "/decisions",
            headers: TypeSafeDecisionAdapter.authHeaders(apiKey: endpoint.apiKey),
            body: Self.body(model: endpoint.modelID, request: request)
        )
        return try Self.parse(json, request: request)
    }

    /// `input_json` takes an object or an array of objects of at most 256 KiB
    /// of compact JSON; anything else goes as text.
    static let inputJSONLimit = 256 * 1024

    static func input(for state: JSONValue) -> JSONValue {
        switch state {
        case let .string(text):
            return .string(text)
        case .object, .array:
            let isObjectArray = state.arrayValue.map { $0.allSatisfy { $0.objectValue != nil } } ?? true
            let text = ModelWireJSON.text(state)
            guard isObjectArray, text.utf8.count <= inputJSONLimit else { return .string(text) }
            return .array([
                .object([
                    "type": .string("message"),
                    "role": .string("user"),
                    "content": .array([.object(["type": .string("input_json"), "data": state])]),
                ]),
            ])
        default:
            return .string(ModelWireJSON.text(state))
        }
    }

    public static func body(model: String, request: DecisionRequest) -> JSONValue {
        let questions: [JSONValue] = request.questions.map { question in
            var object: [String: JSONValue] = ["name": .string(question.id)]
            switch question.kind {
            case let .choice(options):
                object["type"] = .string("choice")
                object["instructions"] = .string(question.instructions)
                object["choices"] = .array(options.map { option in
                    var choice: [String: JSONValue] = ["value": .string(option.id)]
                    if let description = option.description { choice["description"] = .string(description) }
                    return .object(choice)
                })
            case let .noul(criteria):
                // A predicate has no criteria field; what yes and no mean is
                // part of its instructions.
                object["type"] = .string("predicate")
                object["instructions"] = .string(foldedInstructions(question.instructions, criteria: criteria))
            case let .score(levels):
                object["type"] = .string("score")
                object["instructions"] = .string(question.instructions)
                object["levels"] = .array(levels.map { .object(["label": .string($0)]) })
            }
            return .object(object)
        }
        return .object([
            "model": .string(model),
            "input": input(for: request.state),
            "questions": .array(questions),
        ])
    }

    static func foldedInstructions(_ instructions: String, criteria: NoulCriteria?) -> String {
        guard let criteria, criteria.yes != nil || criteria.no != nil else { return instructions }
        var lines = [instructions, ""]
        if let yes = criteria.yes { lines.append("It is true when: \(yes)") }
        if let no = criteria.no { lines.append("It is false when: \(no)") }
        return lines.joined(separator: "\n")
    }

    public static func parse(_ json: JSONValue, request: DecisionRequest) throws -> DecisionResponse {
        guard let answers = json["answers"]?.arrayValue else { throw ModelCallError.invalidResponse }
        let byID = Dictionary(request.questions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [String: DecisionAnswer] = [:]
        for (index, answer) in answers.enumerated() {
            // Answers come back in question order; the name is checked when
            // present and the position is the fallback.
            let name = answer["name"]?.stringValue
                ?? (request.questions.indices.contains(index) ? request.questions[index].id : nil)
            guard let name, let question = byID[name] else { continue }
            if answer["type"]?.stringValue == "refusal" {
                result[name] = .refused
                continue
            }
            result[name] = try parseAnswer(answer, question: question)
        }
        return DecisionResponse(
            answers: result,
            model: json["model"]?.stringValue,
            usage: usage(in: json),
            calibrated: DecisionProviderKind.openAIDecisions.isCalibrated
        )
    }

    /// `usage.input_tokens` / `output_tokens` / `total_tokens`.
    public static func usage(in json: JSONValue) -> ModelTokenUsage? {
        let usage = json["usage"]
        return ModelWireJSON.usage(input: usage?["input_tokens"], output: usage?["output_tokens"], total: usage?["total_tokens"])
    }

    static func parseAnswer(_ answer: JSONValue, question: DecisionQuestion) throws -> DecisionAnswer {
        let type = answer["type"]?.stringValue
        switch question.kind {
        case let .choice(options):
            guard type == "choice",
                  let choice = answer["choice"]?.stringValue,
                  options.contains(where: { $0.id == choice }),
                  let entries = answer["probabilities"]?.arrayValue
            else { throw ModelCallError.invalidResponse }
            var probabilities = Dictionary(uniqueKeysWithValues: options.map { ($0.id, 0.0) })
            for entry in entries {
                if let value = entry["value"]?.stringValue, probabilities[value] != nil {
                    probabilities[value] = entry["probability"]?.doubleValue ?? 0
                }
            }
            return .choice(ChoiceAnswer(choice: choice, probabilities: probabilities, confidence: answer["confidence"]?.doubleValue))
        case .noul:
            guard type == "predicate", let yes = answer["probability"]?.doubleValue else {
                throw ModelCallError.invalidResponse
            }
            return .noul(NoulAnswer(yes: min(1, max(0, yes))))
        case let .score(levels):
            guard type == "score",
                  let score = answer["score"]?.doubleValue,
                  let entries = answer["probabilities"]?.arrayValue
            else { throw ModelCallError.invalidResponse }
            var probabilities = Array(repeating: 0.0, count: levels.count)
            for entry in entries {
                if let level = entry["value"]?.intValue, probabilities.indices.contains(level) {
                    probabilities[level] = entry["probability"]?.doubleValue ?? 0
                }
            }
            return .score(ScoreAnswer(score: score, probabilities: probabilities, confidence: answer["confidence"]?.doubleValue))
        }
    }
}

// MARK: - Gemini Decisions

/// Gemini Decisions — `POST {base}/v1beta/decisions`, `x-goog-api-key`,
/// model `gemini-decision-1`.
///
/// Mapped from https://ai.google.dev/api/decisions (Markdown at
/// `…/api/decisions.md.txt`) and https://ai.google.dev/gemini-api/docs/decisions-api:
/// questions are a map keyed `[A-Za-z0-9_-]{1,64}`, each
/// `{type: noul|choice|score, instructions, criteria}`; a Noul's criteria is
/// `{true_description, false_description}`. Answers come back under the same
/// keys: `noul`/`confidence`, `choice`/`probabilities`/`confidence`, or
/// `score`/`probabilities`/`legend`/`confidence`. A blocked input is HTTP 400
/// with `error.code` `safety`/…, or `prompt_feedback.block_reason` with no
/// answers.
public struct GeminiDecisionsAdapter: DecisionModelAdapter {
    public let kind: DecisionProviderKind = .geminiDecisions
    public let endpoint: DecisionHTTPEndpoint

    public init(endpoint: DecisionHTTPEndpoint) {
        self.endpoint = endpoint
    }

    public func decide(_ request: DecisionRequest) async throws -> DecisionResponse {
        try request.validate()
        let json = try await endpoint.post(
            path: "/v1beta/decisions",
            headers: endpoint.apiKey.isEmpty ? [:] : ["x-goog-api-key": endpoint.apiKey],
            body: Self.body(model: endpoint.modelID, request: request)
        )
        return try Self.parse(json, request: request)
    }

    public static func body(model: String, request: DecisionRequest) -> JSONValue {
        var questions: [String: JSONValue] = [:]
        for question in request.questions {
            var object: [String: JSONValue] = [
                "type": .string(question.kind.typeName),
                "instructions": .string(question.instructions),
            ]
            switch question.kind {
            case let .choice(options):
                object["criteria"] = .object(Dictionary(uniqueKeysWithValues: options.map {
                    // An option without a description is described by its own id.
                    ($0.id, .string($0.description ?? $0.id))
                }))
            case let .noul(criteria):
                if let criteria, criteria.yes != nil || criteria.no != nil {
                    var c: [String: JSONValue] = [:]
                    if let yes = criteria.yes { c["true_description"] = .string(yes) }
                    if let no = criteria.no { c["false_description"] = .string(no) }
                    object["criteria"] = .object(c)
                }
            case let .score(levels):
                object["criteria"] = .array(levels.map(JSONValue.string))
            }
            questions[question.id] = .object(object)
        }
        // The guide's advice: serialize JSON state to text so its keys stay
        // data rather than being read as content blocks.
        let input: JSONValue = state(request.state)
        return .object([
            "model": .string(model),
            "input": input,
            "questions": .object(questions),
        ])
    }

    static func state(_ state: JSONValue) -> JSONValue {
        if case let .string(text) = state { return .string(text) }
        return .string(ModelWireJSON.text(state))
    }

    public static func parse(_ json: JSONValue, request: DecisionRequest) throws -> DecisionResponse {
        if json["prompt_feedback"]?["block_reason"]?.stringValue != nil {
            throw ModelCallError.refused
        }
        guard let answers = json["answers"]?.objectValue else { throw ModelCallError.invalidResponse }
        var result: [String: DecisionAnswer] = [:]
        for question in request.questions {
            guard let answer = answers[question.id] else { continue }
            result[question.id] = try TypeSafeDecisionAdapter.parseKeyedAnswer(answer, question: question, noulKey: "noul")
        }
        return DecisionResponse(
            answers: result,
            model: json["model"]?.stringValue,
            usage: usage(in: json),
            calibrated: DecisionProviderKind.geminiDecisions.isCalibrated
        )
    }

    /// `usage.total_input_tokens` / `total_output_tokens` / `total_tokens`.
    public static func usage(in json: JSONValue) -> ModelTokenUsage? {
        let usage = json["usage"]
        return ModelWireJSON.usage(input: usage?["total_input_tokens"], output: usage?["total_output_tokens"], total: usage?["total_tokens"])
    }
}

// MARK: - Generative fallback

/// Approximates the three primitives with any generative endpoint.
///
/// Each question is its own generation request, so the questions stay
/// independent the way a decision model keeps them. The model is asked for
/// one strict JSON object; anything that does not parse into the documented
/// shape leaves that question unanswered rather than inventing an answer.
/// Every response is `calibrated == false`: these are the model's own
/// guesses at probabilities, not measured ones.
///
/// Each per-question request passes the gateway's checks on its own, after
/// the requests before it were charged. When one is refused — the day's
/// budget ran out, privacy mode came on, the route changed — the questions
/// already answered are kept, the refused ones are absent, and
/// `DecisionResponse.skippedReason` says why. If no question was answered at
/// all, the refusal stands for the whole call and the gateway returns
/// `.unavailable(reason)`. Any other failure fails the whole call; the tokens
/// of the requests that did come back are charged either way.
public struct GenerativeFallbackDecisionAdapter: DecisionModelAdapter {
    public let kind: DecisionProviderKind = .generativeFallback
    private let client: GenerativeModelClient
    private let maxOutputTokens: Int

    public init(client: GenerativeModelClient, maxOutputTokens: Int = 1024) {
        self.client = client
        self.maxOutputTokens = maxOutputTokens
    }

    public func decide(_ request: DecisionRequest) async throws -> DecisionResponse {
        try request.validate()
        let stateText: String = {
            if case let .string(text) = request.state { return text }
            return ModelWireJSON.text(request.state)
        }()
        typealias Outcome = (id: String, answer: DecisionAnswer?, usage: ModelTokenUsage?, refusal: ModelUnavailableReason?)
        let outcomes = try await withThrowingTaskGroup(of: Outcome.self) { group in
            for question in request.questions {
                group.addTask {
                    let prompt = Self.prompt(state: stateText, question: question)
                    do {
                        let result = try await client.generate(GenerationRequest(
                            system: Self.systemPrompt,
                            user: prompt,
                            maxOutputTokens: maxOutputTokens
                        ))
                        return (question.id, Self.parseAnswer(result.text, question: question), result.usage, nil)
                    } catch let refusal as ModelGatewayRefusal {
                        return (question.id, nil, nil, refusal.reason)
                    }
                }
            }
            var collected: [Outcome] = []
            for try await outcome in group { collected.append(outcome) }
            return collected
        }
        var answers: [String: DecisionAnswer] = [:]
        var skipped: ModelUnavailableReason?
        var input = 0, output = 0, total = 0
        var sawUsage = false
        for (id, answer, usage, refusal) in outcomes {
            if let answer { answers[id] = answer }
            if let refusal, skipped == nil { skipped = refusal }
            if let usage {
                sawUsage = true
                input += usage.inputTokens ?? 0
                output += usage.outputTokens ?? 0
                total += usage.total
            }
        }
        if let skipped, answers.isEmpty {
            throw ModelGatewayRefusal(reason: skipped)
        }
        return DecisionResponse(
            answers: answers,
            model: nil,
            usage: sawUsage ? ModelTokenUsage(inputTokens: input, outputTokens: output, reportedTotal: total) : nil,
            calibrated: false,
            skippedReason: skipped
        )
    }

    public static let systemPrompt = """
    You answer exactly one question about the STATE you are given. \
    Reply with a single JSON object in the exact shape requested and nothing else: \
    no prose, no code fence, no explanation.
    """

    public static func prompt(state: String, question: DecisionQuestion) -> String {
        var lines = ["STATE:", state, "", "QUESTION:", question.instructions, ""]
        switch question.kind {
        case let .choice(options):
            lines.append("OPTIONS (id: when it applies):")
            for option in options {
                lines.append("- \(option.id)" + (option.description.map { ": \($0)" } ?? ""))
            }
            lines.append("")
            lines.append(#"Return {"probabilities": {"<option id>": <number 0-1>, ...}} naming every option id exactly once, with the probabilities summing to 1."#)
        case let .noul(criteria):
            if let yes = criteria?.yes { lines.append("Yes means: \(yes)") }
            if let no = criteria?.no { lines.append("No means: \(no)") }
            lines.append(#"Return {"yes": <number 0-1, the probability that the answer is yes>}."#)
        case let .score(levels):
            lines.append("LEVELS (index: description), lowest first:")
            for (index, level) in levels.enumerated() { lines.append("\(index): \(level)") }
            lines.append("")
            lines.append(#"Return {"probabilities": [<number 0-1 for level 0>, ...]} with exactly \#(levels.count) numbers summing to 1."#)
        }
        return lines.joined(separator: "\n")
    }

    /// Reads the one JSON object out of a reply. Tolerates a code fence or a
    /// sentence around it; rejects anything that does not name the
    /// question's own options or levels.
    public static func parseAnswer(_ text: String, question: DecisionQuestion) -> DecisionAnswer? {
        guard let object = extractObject(text) else { return nil }
        switch question.kind {
        case let .choice(options):
            guard let raw = object["probabilities"]?.objectValue else { return nil }
            // Mass on the question's own options only. Probability the model
            // put on an option it invented does not count, and a reply with
            // no positive mass on any real option is no answer — it must not
            // be normalized into an even split.
            let known = options.map { option -> Double in
                guard let value = raw[option.id]?.doubleValue, value.isFinite else { return 0 }
                return max(0, value)
            }
            guard known.reduce(0, +) > 0 else { return nil }
            let values = DecisionMath.normalized(known)
            var probabilities: [String: Double] = [:]
            for (option, value) in zip(options, values) { probabilities[option.id] = value }
            guard let topIndex = values.indices.max(by: { values[$0] < values[$1] }) else { return nil }
            return .choice(ChoiceAnswer(
                choice: options[topIndex].id,
                probabilities: probabilities,
                confidence: DecisionMath.choiceConfidence(values)
            ))
        case .noul:
            guard let yes = object["yes"]?.doubleValue, yes.isFinite else { return nil }
            return .noul(NoulAnswer(yes: min(1, max(0, yes))))
        case let .score(levels):
            let raw: [Double]?
            if let array = object["probabilities"]?.arrayValue {
                raw = array.count == levels.count ? array.map { $0.doubleValue ?? 0 } : nil
            } else if let keyed = object["probabilities"]?.objectValue {
                raw = levels.indices.map { keyed[String($0)]?.doubleValue ?? 0 }
            } else {
                raw = nil
            }
            // Same rule for levels: no positive mass on a real level is no
            // answer (a keyed reply naming only levels that do not exist
            // reads as all zeros here).
            guard let raw else { return nil }
            let clean = raw.map { $0.isFinite ? max(0, $0) : 0 }
            guard clean.reduce(0, +) > 0 else { return nil }
            let probabilities = DecisionMath.normalized(clean)
            return .score(ScoreAnswer(
                score: DecisionMath.expectedScore(probabilities),
                probabilities: probabilities,
                confidence: DecisionMath.scoreConfidence(probabilities)
            ))
        }
    }

    static func extractObject(_ text: String) -> JSONValue? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else {
            return nil
        }
        let candidate = String(text[start...end])
        guard let data = candidate.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              value.objectValue != nil
        else { return nil }
        return value
    }
}
