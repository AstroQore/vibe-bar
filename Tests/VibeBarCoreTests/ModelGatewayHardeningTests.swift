import XCTest
@testable import VibeBarCore

/// The second review round: keys read at send time, an unreadable usage
/// file treated as unknown, a lowered concurrency limit honoured at hand-over,
/// cancellable connection tests with their own timeout, and the generative
/// fallback refusing replies with no mass on real options.
final class ModelGatewayHardeningTests: XCTestCase {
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
    private let purpose = ModelCallPurpose(purpose: "test.hardening", dataClass: .memoryNote)
    private let prompt = GenerationRequest(user: "USER-PROMPT-MARKER", maxOutputTokens: 20)
    private let replacementKey = "sk-test-SYNTHETIC-REPLACEMENT-1111"

    private func settings(concurrency: Int = 1, timeout: Int = 30) -> ModelEndpointSettings {
        ModelEndpointSettings(
            enabled: true,
            generativeEndpoints: [endpoint],
            decisionProviders: [fallback],
            routing: ModelPurposeRouting(decisionProviderID: "dec-fb", generationEndpointID: "gen-1"),
            permittedDataClasses: [.memoryNote],
            budget: ModelBudgetSettings(
                dailyRequestLimit: 1_000, dailyTokenLimit: 1_000_000,
                maxConcurrentRequests: concurrency, requestTimeoutSeconds: timeout
            )
        )
    }

    private func gateway(
        _ box: ModelTestEnvBox,
        transport: ModelHTTPTransport,
        keys: FakeModelKeyStore? = nil,
        clock: ModelTestClock = ModelTestClock(Date(timeIntervalSince1970: 1_800_000_000))
    ) -> ModelGateway {
        ModelGateway(
            environment: { box.env },
            keys: keys ?? FakeModelKeyStore([.generative(id: "gen-1"): syntheticModelKey]),
            transport: transport,
            usageStore: ModelUsageStateStore(homeDirectory: home.path),
            isDemoMode: { false },
            now: { clock.now },
            timeZone: TimeZone(identifier: "UTC")!,
            logSink: { _ in }
        )
    }

    /// Starts one call that holds the only slot (its request blocked on
    /// `latch`) and a second that queues behind it.
    private func startHeldAndQueued(
        _ gate: ModelGateway,
        transport: FakeModelTransport,
        second: @escaping @Sendable () async -> Void
    ) async -> (Task<ModelResult<GenerationResult>, Never>, Task<Void, Never>) {
        let prompt = self.prompt
        let purpose = self.purpose
        let first = Task { await gate.generate(prompt, purpose: purpose) }
        await modelWaitUntil { transport.requests.count == 1 }
        let queued = Task { await second() }
        await modelWaitUntil { await gate.queuedRequestCount() >= 1 }
        return (first, queued)
    }

    // MARK: 1. The key is read at send time

    func testKeyDeletedWhileQueuedIsNeverSent() async {
        let box = ModelTestEnvBox(ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: false))
        let latch = ModelTestLatch()
        let transport = FakeModelTransport { _ in
            await latch.wait()
            return modelChatResponse(content: "ok")
        }
        let keys = FakeModelKeyStore([.generative(id: "gen-1"): syntheticModelKey])
        let gate = gateway(box, transport: transport, keys: keys)
        let result = ResultBox()
        let prompt = self.prompt, purpose = self.purpose
        let (first, queued) = await startHeldAndQueued(gate, transport: transport) {
            result.set(await gate.generate(prompt, purpose: purpose))
        }
        try? keys.delete(.generative(id: "gen-1"))
        latch.release()
        _ = await first.value
        await queued.value

        XCTAssertEqual(result.value?.unavailableReason, .missingAPIKey)
        XCTAssertEqual(transport.requests.count, 1, "the queued request is not sent without its key")
    }

    func testKeyReplacedWhileQueuedSendsTheNewKey() async {
        let box = ModelTestEnvBox(ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: false))
        let latch = ModelTestLatch()
        let transport = FakeModelTransport { _ in
            await latch.wait()
            return modelChatResponse(content: "ok")
        }
        let keys = FakeModelKeyStore([.generative(id: "gen-1"): syntheticModelKey])
        let gate = gateway(box, transport: transport, keys: keys)
        let prompt = self.prompt, purpose = self.purpose
        let (first, queued) = await startHeldAndQueued(gate, transport: transport) {
            _ = await gate.generate(prompt, purpose: purpose)
        }
        try? keys.write(replacementKey, for: .generative(id: "gen-1"))
        latch.release()
        _ = await first.value
        await queued.value

        let headers = transport.requests.map { $0.headers["Authorization"] }
        XCTAssertEqual(headers, ["Bearer \(syntheticModelKey)", "Bearer \(replacementKey)"])
    }

    func testFallbackReadsTheKeyForEachQuestion() async throws {
        let box = ModelTestEnvBox(ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: false))
        let latch = ModelTestLatch()
        let counter = ModelTestCounter()
        let transport = FakeModelTransport { _ in
            if counter.next() == 1 { await latch.wait() }
            return modelChatResponse(content: #"{"yes":0.5}"#)
        }
        let keys = FakeModelKeyStore([.generative(id: "gen-1"): syntheticModelKey])
        let gate = gateway(box, transport: transport, keys: keys)
        let request = DecisionRequest(state: .string("STATE"), questions: [.noul("a", "First?"), .noul("b", "Second?")])
        let purpose = self.purpose
        let call = Task { await gate.decide(request, purpose: purpose) }
        await modelWaitUntil { transport.requests.count == 1 }
        await modelWaitUntil { await gate.queuedRequestCount() == 1 }
        try keys.write(replacementKey, for: .generative(id: "gen-1"))
        latch.release()
        let result = await call.value

        XCTAssertEqual(result.value?.answers.count, 2)
        XCTAssertEqual(transport.requests.map { $0.headers["Authorization"] }, ["Bearer \(syntheticModelKey)", "Bearer \(replacementKey)"])
    }

    // MARK: 2. An unreadable usage file is unknown, not empty

    func testUnreadableUsageFileIsNotOverwrittenAndBlocksBudgetedCalls() async throws {
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let file = base.appendingPathComponent(ModelUsageStateStore.fileName)
        let garbage = Data("{not json".utf8)
        try garbage.write(to: file)

        let box = ModelTestEnvBox(ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: false))
        let transport = FakeModelTransport { _ in modelChatResponse(content: "ok", totalTokens: 17) }
        let clock = ModelTestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let gate = gateway(box, transport: transport, clock: clock)

        let refused = await gate.generate(prompt, purpose: purpose)
        XCTAssertEqual(refused.unavailableReason, .usageStateUnreadable)
        let decision = await gate.decide(ModelGateway.connectionTestDecision, purpose: purpose)
        XCTAssertEqual(decision.unavailableReason, .usageStateUnreadable)
        XCTAssertTrue(transport.requests.isEmpty, "no budgeted request while today's counts are unknown")

        // A connection test is not budgeted and still works — and still
        // does not write over the unknown file.
        let test = await gate.testGenerativeEndpoint(id: "gen-1")
        XCTAssertEqual(test.outcome, .succeeded)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(try Data(contentsOf: file), garbage, "the unreadable file is left exactly as it was")

        // The next local day starts from zero; the old file is quarantined
        // before it is replaced, never silently lost.
        clock.advance(by: 24 * 60 * 60)
        let tomorrow = await gate.generate(prompt, purpose: purpose)
        XCTAssertNotNil(tomorrow.value)
        let names = try FileManager.default.contentsOfDirectory(atPath: base.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("model_usage.json.bad-") }, "\(names)")
        let reread = ModelUsageStateStore(homeDirectory: home.path).load()
        guard case let .loaded(state) = reread else { return XCTFail("expected a readable file, got \(reread)") }
        XCTAssertEqual(state.requests, 1)
    }

    func testUnreadableFileWithAGoodBackupRecoversItsCounts() async throws {
        let store = ModelUsageStateStore(homeDirectory: home.path)
        let day = ModelUsageState.dayKey(for: Date(timeIntervalSince1970: 1_800_000_000), timeZone: TimeZone(identifier: "UTC")!)
        store.save(ModelUsageState(day: day, requests: 5, tokens: 100))
        store.save(ModelUsageState(day: day, requests: 6, tokens: 120)) // keeps the first as .bak
        try Data("garbage".utf8).write(to: store.url)

        let reread = ModelUsageStateStore(homeDirectory: home.path).load()
        guard case let .recovered(state) = reread else { return XCTFail("expected .recovered, got \(reread)") }
        XCTAssertEqual(state.requests, 5)

        let box = ModelTestEnvBox(ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: false))
        let transport = FakeModelTransport { _ in modelChatResponse(content: "ok") }
        let gate = gateway(box, transport: transport)
        let result = await gate.generate(prompt, purpose: purpose)
        XCTAssertNotNil(result.value, "a recovered count is known, so calls continue")
        let usage = await gate.usageSnapshot()
        XCTAssertEqual(usage.requests, 6)
    }

    func testMissingFileIsAFreshStart() {
        let store = ModelUsageStateStore(homeDirectory: home.path)
        guard case .missing = store.load() else { return XCTFail("expected .missing") }
        XCTAssertFalse(store.isWriteSuspended)
    }

    // MARK: 3. Lowering the concurrency limit is honoured at hand-over

    func testLoweredConcurrencyLimitDrainsBeforeAdmittingMore() async {
        let box = ModelTestEnvBox(ModelGatewayEnvironment(settings: settings(concurrency: 2), privacyModeEnabled: false))
        let latches = [ModelTestLatch(), ModelTestLatch(), ModelTestLatch()]
        let counter = ModelTestCounter()
        let transport = FakeModelTransport { _ in
            let index = counter.next() - 1
            await latches[min(index, latches.count - 1)].wait()
            return modelChatResponse(content: "ok")
        }
        let gate = gateway(box, transport: transport)
        let prompt = self.prompt, purpose = self.purpose
        let calls = (0..<3).map { _ in Task { await gate.generate(prompt, purpose: purpose) } }
        await modelWaitUntil { transport.requests.count == 2 }
        await modelWaitUntil { await gate.queuedRequestCount() == 1 }

        box.env.settings.budget.maxConcurrentRequests = 1
        latches[0].release()
        await modelWaitUntil { await gate.inFlightCount() == 1 }
        try? await Task.sleep(for: .milliseconds(50))
        let queuedAfterFirst = await gate.queuedRequestCount()
        XCTAssertEqual(queuedAfterFirst, 1, "two were running; under the new limit of one, the freed slot is taken back")
        XCTAssertEqual(transport.requests.count, 2)

        latches[1].release()
        await modelWaitUntil { transport.requests.count == 3 }
        let queuedAfterSecond = await gate.queuedRequestCount()
        XCTAssertEqual(queuedAfterSecond, 0, "with nothing else running, the queued call is admitted")
        latches[2].release()
        for call in calls { _ = await call.value }
        let inFlight = await gate.inFlightCount()
        XCTAssertEqual(inFlight, 0)
    }

    func testRaisedConcurrencyLimitAdmitsMoreAtTheNextHandOver() async {
        let box = ModelTestEnvBox(ModelGatewayEnvironment(settings: settings(concurrency: 1), privacyModeEnabled: false))
        let latch = ModelTestLatch()
        let counter = ModelTestCounter()
        let transport = FakeModelTransport { _ in
            if counter.next() == 1 { await latch.wait() }
            try? await Task.sleep(for: .milliseconds(30))
            return modelChatResponse(content: "ok")
        }
        let gate = gateway(box, transport: transport)
        let prompt = self.prompt, purpose = self.purpose
        let calls = (0..<3).map { _ in Task { await gate.generate(prompt, purpose: purpose) } }
        await modelWaitUntil { await gate.queuedRequestCount() == 2 }
        box.env.settings.budget.maxConcurrentRequests = 2
        latch.release()
        await modelWaitUntil { transport.requests.count == 3 }
        for call in calls {
            let result = await call.value
            XCTAssertNotNil(result.value)
        }
    }

    // MARK: 5. Connection tests: own timeout, cancellable while queued

    func testConnectionTestUsesItsOwnFixedTimeout() async {
        let box = ModelTestEnvBox(ModelGatewayEnvironment(settings: settings(timeout: 300), privacyModeEnabled: false))
        let transport = FakeModelTransport { _ in modelChatResponse(content: "OK") }
        let gate = gateway(box, transport: transport)
        _ = await gate.testGenerativeEndpoint(id: "gen-1")
        _ = await gate.generate(prompt, purpose: purpose)
        XCTAssertEqual(transport.timeouts, [ModelGateway.connectionTestTimeout, 300])
        XCTAssertEqual(ModelGateway.connectionTestTimeout, 30)
    }

    func testCancellingAQueuedConnectionTestLeavesTheQueueAtOnce() async {
        let box = ModelTestEnvBox(ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: false))
        let latch = ModelTestLatch()
        let transport = FakeModelTransport { _ in
            await latch.wait()
            return modelChatResponse(content: "ok")
        }
        let gate = gateway(box, transport: transport)
        let prompt = self.prompt, purpose = self.purpose
        let first = Task { await gate.generate(prompt, purpose: purpose) }
        await modelWaitUntil { transport.requests.count == 1 }
        let test = Task { await gate.testGenerativeEndpoint(id: "gen-1") }
        await modelWaitUntil { await gate.queuedRequestCount() == 1 }

        test.cancel()
        let outcome = await test.value
        XCTAssertEqual(outcome.outcome, .failed(.cancelled), "the cancelled test returns without waiting for a slot")
        let queued = await gate.queuedRequestCount()
        XCTAssertEqual(queued, 0)

        latch.release()
        _ = await first.value
        XCTAssertEqual(transport.requests.count, 1, "the cancelled test was never sent")
        let inFlight = await gate.inFlightCount()
        XCTAssertEqual(inFlight, 0, "a cancelled waiter takes no slot with it")
    }

    func testConnectionTestSignatureTracksWhatTheTestDependsOn() {
        var config = settings()
        let original = config.connectionTestSignature(generativeID: "gen-1")
        let originalFallback = config.connectionTestSignature(decisionID: "dec-fb")
        XCTAssertNotNil(original)

        config.generativeEndpoints[0].name = "Renamed"
        config.generativeEndpoints[0].apiKeyPresent = false
        XCTAssertEqual(config.connectionTestSignature(generativeID: "gen-1"), original, "a rename does not invalidate a test")

        config.generativeEndpoints[0].baseURL = "https://other.example.com/v1"
        XCTAssertNotEqual(config.connectionTestSignature(generativeID: "gen-1"), original)
        XCTAssertNotEqual(config.connectionTestSignature(decisionID: "dec-fb"), originalFallback,
                          "a fallback depends on the endpoint it borrows")

        config.generativeEndpoints.removeAll()
        XCTAssertNil(config.connectionTestSignature(generativeID: "gen-1"))
        XCTAssertNil(config.connectionTestSignature(decisionID: "missing"))
    }

    // MARK: 4. Fallback replies with no mass on real options are no answer

    func testFallbackChoiceWithMassOnlyOnUnknownOptionsIsUnanswered() {
        let choice = DecisionQuestion.choice("c", "pick", options: [DecisionOption("a"), DecisionOption("b")])
        XCTAssertNil(GenerativeFallbackDecisionAdapter.parseAnswer(#"{"probabilities":{"a":0,"z":1}}"#, question: choice))
        XCTAssertNil(GenerativeFallbackDecisionAdapter.parseAnswer(#"{"probabilities":{"a":-1,"b":0,"z":5}}"#, question: choice))
        // Mass on a real option still counts, and invented options are ignored.
        let answer = GenerativeFallbackDecisionAdapter.parseAnswer(#"{"probabilities":{"a":1,"z":9}}"#, question: choice)
        XCTAssertEqual(answer?.choiceAnswer?.choice, "a")
        XCTAssertEqual(answer?.choiceAnswer?.probabilities["a"], 1)
        XCTAssertEqual(answer?.choiceAnswer?.probabilities["b"], 0)
    }

    func testFallbackScoreWithNoMassOnRealLevelsIsUnanswered() {
        let score = DecisionQuestion.score("s", "rate", levels: ["lo", "mid", "hi"])
        XCTAssertNil(GenerativeFallbackDecisionAdapter.parseAnswer(#"{"probabilities":{"5":1}}"#, question: score))
        XCTAssertNil(GenerativeFallbackDecisionAdapter.parseAnswer(#"{"probabilities":[0,0,0]}"#, question: score))
        XCTAssertNil(GenerativeFallbackDecisionAdapter.parseAnswer(#"{"probabilities":[-1,0,0]}"#, question: score))
        XCTAssertEqual(
            GenerativeFallbackDecisionAdapter.parseAnswer(#"{"probabilities":{"2":1}}"#, question: score)?.scoreAnswer?.score,
            2
        )
    }
}

/// Carries one result out of a task closure.
private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ModelResult<GenerationResult>?
    func set(_ value: ModelResult<GenerationResult>) { lock.withLock { stored = value } }
    var value: ModelResult<GenerationResult>? { lock.withLock { stored } }
}
