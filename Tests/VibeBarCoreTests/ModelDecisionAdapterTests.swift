import XCTest
@testable import VibeBarCore

/// Decision adapters: what each vendor receives and how its answers become
/// the three vendor-neutral primitives. Response fixtures are copied from the
/// vendors' own documentation (source URL on each); nothing touches a network.
final class ModelDecisionAdapterTests: XCTestCase {
    /// The documentation's own example question set: one of each primitive,
    /// asked about the same state.
    private let ticketRequest = DecisionRequest(
        state: .string("I was charged twice for my subscription this month. Please refund the extra charge."),
        questions: [
            .noul("billing", "Is this message about billing?"),
            .choice("tone", "What is the tone of this message?", options: [
                DecisionOption("angry", description: "An upset or hostile message"),
                DecisionOption("calm", description: "A neutral or polite message"),
                DecisionOption("excited", description: "An enthusiastic or eager message"),
            ]),
            .score("urgency", "How urgent is this message?", levels: [
                "Can wait", "Needs attention this week", "Needs attention today",
            ]),
        ]
    )

    private func endpoint(_ kind: DecisionProviderKind, transport: ModelHTTPTransport, base: String? = nil) throws -> DecisionHTTPEndpoint {
        try DecisionHTTPEndpoint(
            baseURL: base ?? kind.defaultBaseURL,
            modelID: kind.defaultModelID,
            apiKey: syntheticModelKey,
            transport: transport,
            timeout: 10
        )
    }

    // MARK: - TypeSafe

    /// Response shape: the `SystemOneResponse` examples (noul / choice /
    /// score) in https://docs.typesafe.ai/api.md, merged into one body.
    private static let typeSafeResponse = """
    {"model":"jev-latest",
     "answers":{
       "billing":{"type":"noul","noul":0.98},
       "tone":{"type":"choice","choice":"calm","confidence":0.7,"probabilities":{"angry":0.15,"calm":0.8,"excited":0.05}},
       "urgency":{"type":"score","score":1.7,"confidence":0.55,
                  "legend":{"0":"Can wait","1":"Needs attention this week","2":"Needs attention today"},
                  "probabilities":{"0":0.1,"1":0.1,"2":0.8}}},
     "usage":{"input_tokens":120,"output_tokens":12}}
    """

    func testTypeSafeRequestMatchesTheSystemOneSchema() async throws {
        let transport = FakeModelTransport(json: Self.typeSafeResponse)
        let response = try await TypeSafeDecisionAdapter(endpoint: endpoint(.typeSafe, transport: transport))
            .decide(ticketRequest)

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url.absoluteString, "https://api.typesafe.ai/v1/systemone")
        XCTAssertEqual(request.headers["Authorization"], "Bearer \(syntheticModelKey)")
        let body = try XCTUnwrap(ModelFixtures.json(request.body))
        XCTAssertEqual(body["model"], .string("jev-latest"))
        XCTAssertEqual(body["state"], ticketRequest.state)
        XCTAssertEqual(body["questions"]?["billing"]?["type"], .string("noul"))
        XCTAssertEqual(body["questions"]?["billing"]?["instructions"], .string("Is this message about billing?"))
        XCTAssertNil(body["questions"]?["billing"]?["criteria"])
        XCTAssertEqual(body["questions"]?["tone"]?["criteria"]?["calm"], .string("A neutral or polite message"))
        XCTAssertEqual(body["questions"]?["urgency"]?["criteria"]?[2], .string("Needs attention today"))

        XCTAssertTrue(response.calibrated)
        XCTAssertEqual(response.model, "jev-latest")
        XCTAssertEqual(response.usage?.total, 132)
        XCTAssertEqual(response.answers["billing"], .noul(NoulAnswer(yes: 0.98)))
        let tone = try XCTUnwrap(response.answers["tone"]?.choiceAnswer)
        XCTAssertEqual(tone.choice, "calm")
        XCTAssertEqual(tone.probabilities["angry"], 0.15)
        XCTAssertEqual(tone.confidence, 0.7)
        let urgency = try XCTUnwrap(response.answers["urgency"]?.scoreAnswer)
        XCTAssertEqual(urgency.score, 1.7)
        XCTAssertEqual(urgency.probabilities, [0.1, 0.1, 0.8])
        XCTAssertEqual(urgency.mostLikelyLevel, 2)
        XCTAssertEqual(urgency.confidence, 0.55)
    }

    func testTypeSafeNoulCriteriaUseTrueAndFalseKeys() throws {
        let request = DecisionRequest(state: .object(["message": .string("Buy now!")]), questions: [
            .noul("spam", "This message contains unsolicited advertising.",
                  criteria: NoulCriteria(yes: "Unsolicited advertising", no: "A legitimate conversation")),
        ])
        let body = TypeSafeDecisionAdapter.body(model: "jev-latest", request: request)
        XCTAssertEqual(body["questions"]?["spam"]?["criteria"]?["true"], .string("Unsolicited advertising"))
        XCTAssertEqual(body["questions"]?["spam"]?["criteria"]?["false"], .string("A legitimate conversation"))
        XCTAssertEqual(body["state"]?["message"], .string("Buy now!"))
    }

    func testTypeSafeErrorsMapPerItsErrorTable() async throws {
        // https://docs.typesafe.ai/api/errors.md
        let cases: [(Int, String, ModelCallError)] = [
            (401, #"{"detail":"Missing or invalid API key"}"#, .authentication),
            (400, #"{"detail":"max_tokens_exceeded"}"#, .contextLengthExceeded),
            (413, "", .contextLengthExceeded),
            (422, #"{"detail":[{"loc":["body","state"],"msg":"Field required","type":"missing"}]}"#, .http(status: 422)),
            (429, "{}", .rateLimited(retryAfter: nil)),
            (529, "{}", .rateLimited(retryAfter: nil)),
        ]
        for (status, body, expected) in cases {
            let transport = FakeModelTransport(status: status, json: body)
            do {
                _ = try await TypeSafeDecisionAdapter(endpoint: endpoint(.typeSafe, transport: transport)).decide(ticketRequest)
                XCTFail("HTTP \(status) must throw")
            } catch {
                XCTAssertEqual(error as? ModelCallError, expected, "HTTP \(status)")
            }
        }
    }

    // MARK: - OpenAI Decisions

    /// Response shape: the predicate example in
    /// https://developers.openai.com/api/reference/resources/decisions/methods/create.md
    /// and the choice / score excerpts in
    /// https://developers.openai.com/api/docs/guides/decisions.md.
    private static let openAIResponse = """
    {"model":"gpt-6-luna",
     "answers":[
       {"type":"predicate","name":"billing","probability":0.95},
       {"type":"choice","name":"tone","choice":"calm",
        "probabilities":[{"value":"angry","probability":0.1},{"value":"calm","probability":0.85},{"value":"excited","probability":0.05}],
        "confidence":0.8},
       {"type":"score","name":"urgency","score":1.1,
        "probabilities":[{"value":0,"label":"Can wait","probability":0.1},{"value":1,"label":"Needs attention this week","probability":0.7},{"value":2,"label":"Needs attention today","probability":0.2}],
        "confidence":0.55}],
     "usage":{"input_tokens":42,"input_tokens_details":{"cached_tokens":0,"cache_write_tokens":0},
              "output_tokens":0,"output_tokens_details":{"reasoning_tokens":0},"total_tokens":42}}
    """

    func testOpenAIDecisionsRequestAndParse() async throws {
        let transport = FakeModelTransport(json: Self.openAIResponse)
        var request = ticketRequest
        request.questions[0] = .noul("billing", "Is this message about billing?", criteria: NoulCriteria(yes: "Payments or refunds"))
        let response = try await OpenAIDecisionsAdapter(endpoint: endpoint(.openAIDecisions, transport: transport)).decide(request)

        let sent = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(sent.url.absoluteString, "https://api.openai.com/v1/decisions")
        XCTAssertEqual(sent.headers["Authorization"], "Bearer \(syntheticModelKey)")
        let body = try XCTUnwrap(ModelFixtures.json(sent.body))
        XCTAssertEqual(body["model"], .string("gpt-6-luna"))
        XCTAssertEqual(body["input"], request.state, "a string state is sent as the input string")
        let questions = try XCTUnwrap(body["questions"]?.arrayValue)
        XCTAssertEqual(questions.count, 3)
        XCTAssertEqual(questions[0]["type"], .string("predicate"))
        XCTAssertEqual(questions[0]["name"], .string("billing"))
        XCTAssertEqual(
            questions[0]["instructions"],
            .string("Is this message about billing?\n\nIt is true when: Payments or refunds"),
            "a predicate has no criteria field, so the criteria join its instructions"
        )
        XCTAssertEqual(questions[1]["choices"]?[0]?["value"], .string("angry"))
        XCTAssertEqual(questions[1]["choices"]?[0]?["description"], .string("An upset or hostile message"))
        XCTAssertEqual(questions[2]["levels"]?[1]?["label"], .string("Needs attention this week"))

        XCTAssertFalse(response.calibrated)
        XCTAssertEqual(response.usage?.total, 42)
        XCTAssertEqual(response.answers["billing"], .noul(NoulAnswer(yes: 0.95)))
        XCTAssertEqual(response.answers["tone"]?.choiceAnswer?.probabilities["calm"], 0.85)
        XCTAssertEqual(response.answers["urgency"]?.scoreAnswer?.probabilities, [0.1, 0.7, 0.2])
        XCTAssertEqual(response.answers["urgency"]?.scoreAnswer?.score, 1.1)
    }

    func testOpenAIDecisionsObjectStateUsesInputJSONAndRefusalIsPerQuestion() throws {
        let request = DecisionRequest(state: .object(["ticket": .object(["subject": .string("Duplicate charge")])]), questions: [
            .noul("a", "Is it about billing?"),
            .noul("b", "Is it about shipping?"),
        ])
        let body = OpenAIDecisionsAdapter.body(model: "gpt-6-luna", request: request)
        XCTAssertEqual(body["input"]?[0]?["role"], .string("user"))
        XCTAssertEqual(body["input"]?[0]?["content"]?[0]?["type"], .string("input_json"))
        XCTAssertEqual(body["input"]?[0]?["content"]?[0]?["data"], request.state)

        let parsed = try OpenAIDecisionsAdapter.parse(try ModelWireJSON.decode(Data("""
        {"model":"gpt-6-luna","answers":[{"type":"refusal","name":"a"},{"type":"predicate","name":"b","probability":0.1}]}
        """.utf8)), request: request)
        XCTAssertEqual(parsed.answers["a"], .refused)
        XCTAssertEqual(parsed.answers["b"], .noul(NoulAnswer(yes: 0.1)))
    }

    // MARK: - Gemini Decisions

    /// Response shape: the multi-question example in
    /// https://ai.google.dev/gemini-api/docs/decisions-api (answers keyed by
    /// question, `usage.total_input_tokens`).
    private static let geminiResponse = """
    {"answers":{
       "billing":{"type":"noul","noul":0.99,"confidence":0.99},
       "tone":{"type":"choice","choice":"calm","probabilities":{"calm":0.76,"angry":0.18,"excited":0.06},"confidence":0.76},
       "urgency":{"type":"score","score":2.99,"legend":{"0":"Can wait","1":"Needs attention this week","2":"Needs attention today"},
                  "probabilities":{"0":0.0,"1":0.01,"2":0.99},"confidence":0.99}},
     "usage":{"total_input_tokens":324,"input_tokens_by_modality":[{"modality":"text","tokens":324}],"total_output_tokens":0,"total_tokens":324}}
    """

    func testGeminiDecisionsRequestAndParse() async throws {
        let transport = FakeModelTransport(json: Self.geminiResponse)
        var request = ticketRequest
        request.state = .object(["order": .object(["id": .string("8821")])])
        request.questions[0] = .noul("billing", "Is this message about billing?",
                                     criteria: NoulCriteria(yes: "Payments", no: "Anything else"))
        let response = try await GeminiDecisionsAdapter(endpoint: endpoint(.geminiDecisions, transport: transport)).decide(request)

        let sent = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(sent.url.absoluteString, "https://generativelanguage.googleapis.com/v1beta/decisions")
        XCTAssertEqual(sent.headers["x-goog-api-key"], syntheticModelKey)
        let body = try XCTUnwrap(ModelFixtures.json(sent.body))
        XCTAssertEqual(body["model"], .string("gemini-decision-1"))
        XCTAssertEqual(body["input"], .string(#"{"order":{"id":"8821"}}"#), "JSON state is serialized to text, as the guide advises")
        XCTAssertEqual(body["questions"]?["billing"]?["criteria"]?["true_description"], .string("Payments"))
        XCTAssertEqual(body["questions"]?["billing"]?["criteria"]?["false_description"], .string("Anything else"))
        XCTAssertEqual(body["questions"]?["tone"]?["criteria"]?["angry"], .string("An upset or hostile message"))
        XCTAssertEqual(body["questions"]?["urgency"]?["criteria"]?[0], .string("Can wait"))

        XCTAssertTrue(response.calibrated)
        XCTAssertEqual(response.usage?.total, 324)
        XCTAssertEqual(response.answers["billing"], .noul(NoulAnswer(yes: 0.99)))
        XCTAssertEqual(response.answers["tone"]?.choiceAnswer?.choice, "calm")
        XCTAssertEqual(response.answers["urgency"]?.scoreAnswer?.probabilities, [0.0, 0.01, 0.99])
    }

    func testGeminiSafetyBlockIsRefused() async throws {
        // https://ai.google.dev/gemini-api/docs/decisions-api — "When input
        // safety filters block a request…"
        let transport = FakeModelTransport(status: 400, json: #"{"error":{"code":"safety","message":"Request blocked due to safety violations."}}"#)
        do {
            _ = try await GeminiDecisionsAdapter(endpoint: endpoint(.geminiDecisions, transport: transport)).decide(ticketRequest)
            XCTFail("must throw")
        } catch {
            XCTAssertEqual(error as? ModelCallError, .refused)
        }
        XCTAssertThrowsError(try GeminiDecisionsAdapter.parse(
            try ModelWireJSON.decode(Data(#"{"answers":{},"prompt_feedback":{"block_reason":"safety"}}"#.utf8)),
            request: ticketRequest
        )) { XCTAssertEqual($0 as? ModelCallError, .refused) }
    }

    func testAnswerOutsideTheOptionsIsRejected() {
        XCTAssertThrowsError(try TypeSafeDecisionAdapter.parse(
            try ModelWireJSON.decode(Data(#"{"answers":{"tone":{"type":"choice","choice":"furious","confidence":1,"probabilities":{"furious":1}}}}"#.utf8)),
            request: ticketRequest
        )) { XCTAssertEqual($0 as? ModelCallError, .invalidResponse) }
    }

    // MARK: - Validation

    func testRequestValidationRunsBeforeAnythingIsSent() async throws {
        let transport = FakeModelTransport(json: Self.typeSafeResponse)
        let adapter = TypeSafeDecisionAdapter(endpoint: try endpoint(.typeSafe, transport: transport))
        let invalid: [DecisionRequest] = [
            DecisionRequest(state: .string("x"), questions: []),
            DecisionRequest(state: .string("x"), questions: [.noul("bad id", "ok?")]),
            DecisionRequest(state: .string("x"), questions: [.noul("a", "ok?"), .noul("a", "again?")]),
            DecisionRequest(state: .string("x"), questions: [.noul("a", "   ")]),
            DecisionRequest(state: .string("x"), questions: [.choice("a", "pick", options: [DecisionOption("only")])]),
            DecisionRequest(state: .string("x"), questions: [.choice("a", "pick", options: [DecisionOption("x"), DecisionOption("x")])]),
            DecisionRequest(state: .string("x"), questions: [.choice("a", "pick", options: [DecisionOption(" x"), DecisionOption("y")])]),
            DecisionRequest(state: .string("x"), questions: [.score("a", "rate", levels: ["one"])]),
            DecisionRequest(state: .string("x"), questions: [.score("a", "rate", levels: Array(repeating: "lvl", count: 11))]),
            DecisionRequest(state: .string("x"), questions: [.noul(String(repeating: "a", count: 65), "ok?")]),
        ]
        for request in invalid {
            do {
                _ = try await adapter.decide(request)
                XCTFail("must be rejected: \(request.questions.map(\.id))")
            } catch {
                guard case .invalidRequest = error as? ModelCallError else {
                    return XCTFail("expected invalidRequest, got \(error)")
                }
            }
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    // MARK: - Generative fallback

    func testFallbackAsksOneIndependentQuestionPerRequestAndIsNotCalibrated() async throws {
        let transport = FakeModelTransport { request in
            let prompt = ModelFixtures.json(request.body)?["messages"]?[1]?["content"]?.stringValue ?? ""
            let reply: String
            if prompt.contains("Is this message about billing?") {
                reply = #"{"yes": 0.9}"#
            } else if prompt.contains("What is the tone") {
                reply = "```json\n{\"probabilities\": {\"angry\": 1, \"calm\": 3, \"excited\": 0}}\n```"
            } else {
                reply = #"Sure. {"probabilities": [0, 0.5, 0.5]}"#
            }
            let escaped = String(data: try JSONEncoder().encode(reply), encoding: .utf8)!
            return ModelHTTPResponse(status: 200, body: Data("""
            {"choices":[{"message":{"content":\(escaped)},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":2,"total_tokens":12}}
            """.utf8))
        }
        let generative = try HTTPGenerativeModelClient(
            wireProtocol: .openAIChat, baseURL: "https://llm.example.com/v1", modelID: "m", apiKey: "", transport: transport, timeout: 5
        )
        let response = try await GenerativeFallbackDecisionAdapter(client: generative).decide(ticketRequest)

        XCTAssertEqual(transport.requests.count, 3, "one request per question keeps the answers independent")
        for request in transport.requests {
            let prompt = ModelFixtures.json(request.body)?["messages"]?[1]?["content"]?.stringValue ?? ""
            let mentioned = ticketRequest.questions.filter { prompt.contains($0.instructions) }
            XCTAssertEqual(mentioned.count, 1, "a prompt must not show another question")
        }
        XCTAssertFalse(response.calibrated)
        XCTAssertEqual(response.usage?.total, 36)
        XCTAssertEqual(response.answers["billing"], .noul(NoulAnswer(yes: 0.9)))
        let tone = try XCTUnwrap(response.answers["tone"]?.choiceAnswer)
        XCTAssertEqual(tone.choice, "calm")
        XCTAssertEqual(tone.probabilities["calm"] ?? 0, 0.75, accuracy: 1e-9)
        XCTAssertEqual(tone.confidence ?? 0, (0.75 - 1.0 / 3) / (1 - 1.0 / 3), accuracy: 1e-9)
        let urgency = try XCTUnwrap(response.answers["urgency"]?.scoreAnswer)
        XCTAssertEqual(urgency.score, 1.5, accuracy: 1e-9)
        // TypeSafe's worked example: (0, 0.5, 0.5) has confidence 0.25.
        XCTAssertEqual(urgency.confidence ?? 0, 0.25, accuracy: 1e-9)
    }

    func testFallbackLeavesUnparseableAnswersUnanswered() {
        let choice = DecisionQuestion.choice("c", "pick", options: [DecisionOption("a"), DecisionOption("b")])
        XCTAssertNil(GenerativeFallbackDecisionAdapter.parseAnswer("I think a.", question: choice))
        XCTAssertNil(GenerativeFallbackDecisionAdapter.parseAnswer(#"{"probabilities":{"z":1}}"#, question: choice))
        XCTAssertNil(GenerativeFallbackDecisionAdapter.parseAnswer(#"{"probabilities":{"a":0,"b":0}}"#, question: choice))
        let score = DecisionQuestion.score("s", "rate", levels: ["lo", "hi"])
        XCTAssertNil(GenerativeFallbackDecisionAdapter.parseAnswer(#"{"probabilities":[1,0,0]}"#, question: score), "wrong level count")
        XCTAssertNil(GenerativeFallbackDecisionAdapter.parseAnswer(#"{"no":1}"#, question: .noul("n", "ok?")))
        XCTAssertEqual(
            GenerativeFallbackDecisionAdapter.parseAnswer(#"{"yes": 1.7}"#, question: .noul("n", "ok?")),
            .noul(NoulAnswer(yes: 1)),
            "probabilities are clamped"
        )
    }

    func testFallbackPromptCarriesOnlyItsOwnQuestion() {
        let prompt = GenerativeFallbackDecisionAdapter.prompt(state: "STATE TEXT", question: ticketRequest.questions[2])
        XCTAssertTrue(prompt.contains("STATE TEXT"))
        XCTAssertTrue(prompt.contains("2: Needs attention today"))
        XCTAssertTrue(prompt.contains("exactly 3 numbers"))
        XCTAssertFalse(prompt.contains("urgency"), "the question id is for code, not for the model")
    }

    // MARK: - Math

    func testConfidenceFormulasMatchTypeSafeDocs() {
        // https://docs.typesafe.ai/confidence.md
        XCTAssertEqual(DecisionMath.choiceConfidence([0.6, 0.3, 0.1]), 0.4, accuracy: 1e-9)
        XCTAssertEqual(DecisionMath.choiceConfidence([0.6, 0.2, 0.2]), 0.4, accuracy: 1e-9)
        XCTAssertEqual(DecisionMath.scoreConfidence([0, 0.5, 0.5]), 0.25, accuracy: 1e-9)
        XCTAssertEqual(DecisionMath.scoreConfidence([0.5, 0, 0.5]), 0, accuracy: 1e-9)
        XCTAssertEqual(DecisionMath.normalized([0, 0]), [0.5, 0.5])
        XCTAssertEqual(DecisionMath.expectedScore([0.1, 0.7, 0.2]), 1.1, accuracy: 1e-9)
    }
}
