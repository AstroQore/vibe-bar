import XCTest
@testable import VibeBarCore

/// What happens to a request that waits for a concurrency slot, and how the
/// generative fallback's per-question requests are charged. A queued call
/// must be checked again when its slot comes up, and every response's tokens
/// must count before the next request is allowed out.
final class ModelGatewayQueueTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = try makeTemporaryModelHome()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: - Fixtures

    private let endpoint = GenerativeEndpointConfig(
        id: "gen-1", name: "Test LLM", wireProtocol: .openAIChat,
        baseURL: "https://llm.example.com/v1", modelID: "test-model-1", apiKeyPresent: true
    )
    private let fallback = DecisionProviderConfig(id: "dec-fb", name: "Fallback", kind: .generativeFallback, fallbackEndpointID: "gen-1")
    private let purpose = ModelCallPurpose(purpose: "test.queue", dataClass: .memoryNote)
    private let prompt = GenerationRequest(user: "USER-PROMPT-MARKER", maxOutputTokens: 20)

    private func settings(concurrency: Int = 1, tokenLimit: Int = 1_000_000) -> ModelEndpointSettings {
        ModelEndpointSettings(
            enabled: true,
            generativeEndpoints: [endpoint],
            decisionProviders: [fallback],
            routing: ModelPurposeRouting(decisionProviderID: "dec-fb", generationEndpointID: "gen-1"),
            permittedDataClasses: [.memoryNote],
            budget: ModelBudgetSettings(dailyRequestLimit: 1_000, dailyTokenLimit: tokenLimit, maxConcurrentRequests: concurrency)
        )
    }

    private final class EnvBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _env: ModelGatewayEnvironment
        init(_ env: ModelGatewayEnvironment) { _env = env }
        var env: ModelGatewayEnvironment {
            get { lock.withLock { _env } }
            set { lock.withLock { _env = newValue } }
        }
    }

    /// Holds the first request open until the test lets it go.
    private final class Latch: @unchecked Sendable {
        private let lock = NSLock()
        private var released = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { continuation in
                let resumeNow: Bool = lock.withLock {
                    if released { return true }
                    waiting.append(continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }

        func release() {
            let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
                released = true
                defer { waiting.removeAll() }
                return waiting
            }
            pending.forEach { $0.resume() }
        }
    }

    private func gateway(_ box: EnvBox, transport: ModelHTTPTransport) -> ModelGateway {
        ModelGateway(
            environment: { box.env },
            keys: FakeModelKeyStore([.generative(id: "gen-1"): syntheticModelKey]),
            transport: transport,
            usageStore: ModelUsageStateStore(homeDirectory: home.path),
            isDemoMode: { false },
            now: { Date(timeIntervalSince1970: 1_800_000_000) },
            timeZone: TimeZone(identifier: "UTC")!,
            logSink: { _ in }
        )
    }

    private static func chatResponse(content: String, totalTokens: Int) -> ModelHTTPResponse {
        let escaped = String(data: try! JSONEncoder().encode(content), encoding: .utf8)!
        return ModelHTTPResponse(status: 200, body: Data("""
        {"choices":[{"message":{"content":\(escaped)},"finish_reason":"stop"}],
         "usage":{"prompt_tokens":\(totalTokens - 1),"completion_tokens":1,"total_tokens":\(totalTokens)}}
        """.utf8))
    }

    private func waitUntil(_ condition: @escaping () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("condition never became true", file: file, line: line)
    }

    // MARK: - Queued calls are checked again

    /// One call holds the only slot; a second waits for it. While it waits,
    /// `change` is applied. When the slot frees, the second call must not be
    /// sent and must report `expected`.
    private func assertQueuedCallIsStopped(
        by change: (inout ModelGatewayEnvironment) -> Void,
        expected: ModelUnavailableReason,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let box = EnvBox(ModelGatewayEnvironment(settings: settings(concurrency: 1), privacyModeEnabled: false))
        let latch = Latch()
        let transport = FakeModelTransport { _ in
            await latch.wait()
            return Self.chatResponse(content: "first", totalTokens: 10)
        }
        let gate = gateway(box, transport: transport)
        let prompt = self.prompt
        let purpose = self.purpose

        let first = Task { await gate.generate(prompt, purpose: purpose) }
        await waitUntil { transport.requests.count == 1 }
        let second = Task { await gate.generate(prompt, purpose: purpose) }
        await waitUntil { await gate.queuedRequestCount() == 1 }

        var env = box.env
        change(&env)
        box.env = env
        latch.release()

        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertNotNil(firstResult.value, "the request already in flight completes", file: file, line: line)
        XCTAssertEqual(secondResult.unavailableReason, expected, file: file, line: line)
        XCTAssertEqual(transport.requests.count, 1, "the queued request is never sent", file: file, line: line)
    }

    func testQueuedCallIsNotSentAfterPrivacyModeTurnsOn() async {
        await assertQueuedCallIsStopped(by: { $0.privacyModeEnabled = true }, expected: .privacyMode)
    }

    func testQueuedCallIsNotSentAfterTheMasterSwitchTurnsOff() async {
        await assertQueuedCallIsStopped(by: { $0.settings.enabled = false }, expected: .disabled)
    }

    func testQueuedCallIsNotSentAfterItsDataClassIsRevoked() async {
        await assertQueuedCallIsStopped(by: { $0.settings.permittedDataClasses = [.metadataOnly] }, expected: .notPermitted)
    }

    func testQueuedCallIsNotSentAfterTheRouteIsTurnedOff() async {
        await assertQueuedCallIsStopped(by: { $0.settings.routing.generationEndpointID = nil }, expected: .notConfigured)
    }

    func testQueuedCallIsNotSentAfterTheRouteMovesToAnotherEndpoint() async {
        await assertQueuedCallIsStopped(by: { env in
            env.settings.generativeEndpoints.append(GenerativeEndpointConfig(
                id: "gen-2", name: "Other", wireProtocol: .openAIChat, baseURL: "https://other.example.com/v1", modelID: "m"
            ))
            env.settings.routing.generationEndpointID = "gen-2"
        }, expected: .notConfigured)
    }

    func testQueuedCallIsNotSentAfterTheEndpointURLChanges() async {
        await assertQueuedCallIsStopped(by: { $0.settings.generativeEndpoints[0].baseURL = "https://elsewhere.example.com/v1" },
                                        expected: .notConfigured)
    }

    func testFallbackQuestionsStopWhenPrivacyModeTurnsOnMidCall() async throws {
        let box = EnvBox(ModelGatewayEnvironment(settings: settings(concurrency: 1), privacyModeEnabled: false))
        let latch = Latch()
        let transport = FakeModelTransport { _ in
            await latch.wait()
            return Self.chatResponse(content: #"{"yes":0.7}"#, totalTokens: 10)
        }
        let gate = gateway(box, transport: transport)
        let request = DecisionRequest(state: .string("STATE"), questions: (1...3).map { .noul("q\($0)", "Question \($0)?") })
        let purpose = self.purpose
        let call = Task { await gate.decide(request, purpose: purpose) }
        await waitUntil { transport.requests.count == 1 }
        await waitUntil { await gate.queuedRequestCount() == 2 }
        box.env.privacyModeEnabled = true
        latch.release()

        let result = await call.value
        XCTAssertEqual(transport.requests.count, 1, "no per-question request goes out after privacy mode is on")
        let response = try XCTUnwrap(result.value, "the answer that came back is kept")
        XCTAssertEqual(response.answers.count, 1)
        XCTAssertEqual(response.skippedReason, .privacyMode)
    }

    // MARK: - Fallback tokens are charged per response

    func testFallbackStopsOnceTheTokenBudgetIsSpent() async throws {
        let box = EnvBox(ModelGatewayEnvironment(settings: settings(concurrency: 1, tokenLimit: 1_000), privacyModeEnabled: false))
        let transport = FakeModelTransport { _ in Self.chatResponse(content: #"{"yes":0.6}"#, totalTokens: 1_500) }
        let gate = gateway(box, transport: transport)
        let request = DecisionRequest(state: .string("STATE"), questions: (1...4).map { .noul("q\($0)", "Question \($0)?") })

        let result = await gate.decide(request, purpose: purpose)

        XCTAssertEqual(transport.requests.count, 1, "only the first question is sent; its 1,500 tokens spend the budget")
        let response = try XCTUnwrap(result.value)
        XCTAssertEqual(response.answers.count, 1)
        XCTAssertEqual(response.skippedReason, .budgetExhausted(.tokens))
        XCTAssertFalse(response.calibrated)
        let usage = await gate.usageSnapshot()
        XCTAssertEqual(usage.tokens, 1_500)
        XCTAssertEqual(usage.requests, 1)
        XCTAssertEqual(usage.refusedByBudget, 3)

        // The next call finds the budget spent before sending anything.
        let next = await gate.decide(request, purpose: purpose)
        XCTAssertEqual(next.unavailableReason, .budgetExhausted(.tokens))
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testFallbackChargesTokensOfAnsweredQuestionsWhenALaterOneFails() async throws {
        let box = EnvBox(ModelGatewayEnvironment(settings: settings(concurrency: 1), privacyModeEnabled: false))
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.withLock { value += 1; return value } }
        }
        let counter = Counter()
        let transport = FakeModelTransport { _ in
            if counter.next() == 2 {
                return ModelHTTPResponse(status: 500, body: Data("{}".utf8))
            }
            return Self.chatResponse(content: #"{"yes":0.4}"#, totalTokens: 100)
        }
        let gate = gateway(box, transport: transport)
        let request = DecisionRequest(state: .string("STATE"), questions: (1...3).map { .noul("q\($0)", "Question \($0)?") })

        let result = await gate.decide(request, purpose: purpose)

        XCTAssertEqual(result.error, .server(status: 500))
        let usage = await gate.usageSnapshot()
        let successful = transport.requests.count - 1
        XCTAssertGreaterThanOrEqual(successful, 1)
        XCTAssertEqual(usage.tokens, 100 * successful, "every response that came back was charged")
        XCTAssertEqual(usage.requests, transport.requests.count)
    }

    func testSingleRequestTokensAreChargedEvenWhenTheAnswerIsRefused() async {
        let box = EnvBox(ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: false))
        let transport = FakeModelTransport(json: #"{"choices":[{"message":{"content":null,"refusal":"no"},"finish_reason":"stop"}],"usage":{"prompt_tokens":40,"completion_tokens":2,"total_tokens":42}}"#)
        let gate = gateway(box, transport: transport)
        let result = await gate.generate(prompt, purpose: purpose)
        XCTAssertEqual(result.error, .refused)
        let usage = await gate.usageSnapshot()
        XCTAssertEqual(usage.tokens, 42)
    }
}
