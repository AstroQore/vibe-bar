import XCTest
@testable import VibeBarCore

/// `ModelGateway`: the gates in front of every request, routing, the budget,
/// the state file and the privacy guarantees. All traffic goes to
/// `FakeModelTransport`, keys to `FakeModelKeyStore`, and the state file to a
/// temporary home.
final class ModelGatewayTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = try makeTemporaryModelHome()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: - Fixtures

    private let generative = GenerativeEndpointConfig(
        id: "gen-1", name: "Test LLM", wireProtocol: .openAIChat,
        baseURL: "https://llm.example.com/v1", modelID: "test-model-1", apiKeyPresent: true
    )
    private let typeSafe = DecisionProviderConfig(id: "dec-1", name: "Jev", kind: .typeSafe, apiKeyPresent: true)
    private let fallback = DecisionProviderConfig(id: "dec-2", name: "Fallback", kind: .generativeFallback, fallbackEndpointID: "gen-1")

    private func settings(
        enabled: Bool = true,
        permitted: Set<ModelDataClass> = [.memoryNote],
        decision: String? = "dec-1",
        generation: String? = "gen-1",
        budget: ModelBudgetSettings = .default
    ) -> ModelEndpointSettings {
        ModelEndpointSettings(
            enabled: enabled,
            generativeEndpoints: [generative],
            decisionProviders: [typeSafe, fallback],
            routing: ModelPurposeRouting(decisionProviderID: decision, generationEndpointID: generation),
            permittedDataClasses: permitted,
            budget: budget
        )
    }

    private let purpose = ModelCallPurpose(purpose: "test.summarize", dataClass: .memoryNote)
    private let prompt = GenerationRequest(system: "SYSTEM-TEXT-MARKER", user: "USER-PROMPT-MARKER", maxOutputTokens: 50)

    private final class Holder: @unchecked Sendable {
        private let lock = NSLock()
        private var _env: ModelGatewayEnvironment
        init(_ env: ModelGatewayEnvironment) { _env = env }
        var env: ModelGatewayEnvironment {
            get { lock.lock(); defer { lock.unlock() }; return _env }
            set { lock.lock(); _env = newValue; lock.unlock() }
        }
    }

    private func gateway(
        _ holder: Holder,
        transport: ModelHTTPTransport = FakeModelTransport(json: ModelFixtures.openAIChatOK),
        keys: FakeModelKeyStore = FakeModelKeyStore([.generative(id: "gen-1"): syntheticModelKey, .decision(id: "dec-1"): syntheticModelKey]),
        demo: Bool = false,
        clock: ModelTestClock = ModelTestClock(Date(timeIntervalSince1970: 1_800_000_000)),
        logs: LogCollector = LogCollector(),
        store: ModelUsageStateStore? = nil
    ) -> ModelGateway {
        ModelGateway(
            environment: { holder.env },
            keys: keys,
            transport: transport,
            usageStore: store ?? ModelUsageStateStore(homeDirectory: home.path),
            isDemoMode: { demo },
            now: { clock.now },
            timeZone: TimeZone(identifier: "UTC")!,
            logSink: { logs.append($0) }
        )
    }

    // MARK: - Defaults and gates

    func testDefaultsAreOffAndPermitNothing() async {
        XCTAssertFalse(ModelEndpointSettings.default.enabled)
        XCTAssertTrue(ModelEndpointSettings.default.permittedDataClasses.isEmpty)
        XCTAssertNil(ModelEndpointSettings.default.routing.decisionProviderID)
        XCTAssertNil(ModelEndpointSettings.default.routing.generationEndpointID)
        XCTAssertFalse(AppSettings.default.modelEndpoints.enabled)

        let transport = FakeModelTransport(json: ModelFixtures.openAIChatOK)
        let gate = gateway(Holder(ModelGatewayEnvironment(settings: .default, privacyModeEnabled: false)), transport: transport)
        let result = await gate.generate(prompt, purpose: purpose)
        XCTAssertEqual(result.unavailableReason, .disabled)
        let decision = await gate.decide(ModelGateway.connectionTestDecision, purpose: purpose)
        XCTAssertEqual(decision.unavailableReason, .disabled)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testEveryGateDegradesToUnavailableWithoutSending() async {
        let transport = FakeModelTransport(json: ModelFixtures.openAIChatOK)
        let cases: [(ModelGatewayEnvironment, Bool, ModelUnavailableReason)] = [
            (ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: true), false, .privacyMode),
            (ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: false), true, .demoMode),
            (ModelGatewayEnvironment(settings: settings(enabled: false), privacyModeEnabled: false), false, .disabled),
            (ModelGatewayEnvironment(settings: settings(permitted: []), privacyModeEnabled: false), false, .notPermitted),
            (ModelGatewayEnvironment(settings: settings(permitted: [.metadataOnly]), privacyModeEnabled: false), false, .notPermitted),
            (ModelGatewayEnvironment(settings: settings(generation: nil), privacyModeEnabled: false), false, .notConfigured),
        ]
        for (env, demo, expected) in cases {
            let gate = gateway(Holder(env), transport: transport, demo: demo)
            let result = await gate.generate(prompt, purpose: purpose)
            XCTAssertEqual(result.unavailableReason, expected)
            let availability = await gate.availability(for: .generation, dataClass: .memoryNote)
            XCTAssertEqual(availability, expected)
        }
        XCTAssertTrue(transport.requests.isEmpty, "no gate may let a request through")
    }

    func testPrivacyModeWinsOverEverythingIncludingTests() async {
        let transport = FakeModelTransport(json: ModelFixtures.openAIChatOK)
        let gate = gateway(Holder(ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: true)), transport: transport)
        let test = await gate.testGenerativeEndpoint(id: "gen-1")
        XCTAssertEqual(test.outcome, .unavailable(.privacyMode))
        let decisionTest = await gate.testDecisionProvider(id: "dec-1")
        XCTAssertEqual(decisionTest.outcome, .unavailable(.privacyMode))
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testDemoModeSimulatesTestsAndSendsNothing() async {
        let transport = FakeModelTransport(json: ModelFixtures.openAIChatOK)
        let gate = gateway(Holder(ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: false)), transport: transport, demo: true)
        let test = await gate.testGenerativeEndpoint(id: "gen-1")
        XCTAssertEqual(test.outcome, .succeeded)
        XCTAssertTrue(test.simulated)
        let decide = await gate.decide(ModelGateway.connectionTestDecision, purpose: purpose)
        XCTAssertEqual(decide.unavailableReason, .demoMode)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testMissingKeyAndLockedVault() async {
        let transport = FakeModelTransport(json: ModelFixtures.openAIChatOK)
        let env = Holder(ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: false))
        let none = await gateway(env, transport: transport, keys: FakeModelKeyStore()).generate(prompt, purpose: purpose)
        XCTAssertEqual(none.unavailableReason, .missingAPIKey)
        let locked = FakeModelKeyStore([.generative(id: "gen-1"): syntheticModelKey])
        locked.unavailable = true
        let lockedResult = await gateway(env, transport: transport, keys: locked).generate(prompt, purpose: purpose)
        XCTAssertEqual(lockedResult.unavailableReason, .credentialUnavailable)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testLoopbackEndpointNeedsNoKey() async {
        var config = settings()
        config.generativeEndpoints[0].baseURL = "http://localhost:11434/v1"
        let transport = FakeModelTransport(json: ModelFixtures.openAIChatOK)
        let result = await gateway(Holder(ModelGatewayEnvironment(settings: config, privacyModeEnabled: false)), transport: transport, keys: FakeModelKeyStore())
            .generate(prompt, purpose: purpose)
        XCTAssertEqual(result.value?.text, "Hello from OpenAI")
        XCTAssertNil(transport.requests.first?.headers["Authorization"])
    }

    func testRemotePlainHTTPEndpointIsNeverCalled() async {
        var config = settings()
        config.generativeEndpoints[0].baseURL = "http://llm.example.com/v1"
        let transport = FakeModelTransport(json: ModelFixtures.openAIChatOK)
        let gate = gateway(Holder(ModelGatewayEnvironment(settings: config, privacyModeEnabled: false)), transport: transport)
        let result = await gate.generate(prompt, purpose: purpose)
        XCTAssertEqual(result.unavailableReason, .invalidConfiguration)
        let test = await gate.testGenerativeEndpoint(id: "gen-1")
        XCTAssertEqual(test.outcome, .unavailable(.invalidConfiguration))
        XCTAssertTrue(transport.requests.isEmpty)
    }

    // MARK: - Routing

    func testGenerationAndDecisionRoutes() async throws {
        let typeSafeTransport = FakeModelTransport { request in
            if request.url.path == "/v1/systemone" {
                return ModelHTTPResponse(status: 200, body: Data(#"{"model":"jev-1.14.0","answers":{"connection_test":{"type":"noul","noul":0.97}},"usage":{"input_tokens":30,"output_tokens":1}}"#.utf8))
            }
            return ModelHTTPResponse(status: 200, body: Data(ModelFixtures.openAIChatOK.utf8))
        }
        let holder = Holder(ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: false))
        let gate = gateway(holder, transport: typeSafeTransport)

        let text = await gate.generate(prompt, purpose: purpose)
        XCTAssertEqual(text.value?.text, "Hello from OpenAI")
        let decision = await gate.decide(ModelGateway.connectionTestDecision, purpose: purpose)
        XCTAssertEqual(decision.value?.answers["connection_test"], .noul(NoulAnswer(yes: 0.97)))
        XCTAssertEqual(decision.value?.calibrated, true)
        XCTAssertEqual(typeSafeTransport.requests.map(\.url.host), ["llm.example.com", "api.typesafe.ai"])

        // Switch the decision route to the fallback: it borrows the
        // generative endpoint and reports uncalibrated probabilities.
        holder.env.settings.routing.decisionProviderID = "dec-2"
        let fallbackTransport = FakeModelTransport { _ in
            ModelHTTPResponse(status: 200, body: Data(#"{"choices":[{"message":{"content":"{\"yes\":0.8}"},"finish_reason":"stop"}]}"#.utf8))
        }
        let fallbackGate = gateway(holder, transport: fallbackTransport)
        let approximated = await fallbackGate.decide(ModelGateway.connectionTestDecision, purpose: purpose)
        XCTAssertEqual(approximated.value?.calibrated, false)
        XCTAssertEqual(approximated.value?.answers["connection_test"], .noul(NoulAnswer(yes: 0.8)))
        XCTAssertEqual(fallbackTransport.requests.first?.url.host, "llm.example.com")
    }

    func testDanglingRoutesReadAsOff() throws {
        var config = settings()
        config.routing = ModelPurposeRouting(decisionProviderID: "gone", generationEndpointID: "also-gone")
        config.decisionProviders[1].fallbackEndpointID = "missing"
        let sanitized = config.sanitized
        XCTAssertNil(sanitized.routing.decisionProviderID)
        XCTAssertNil(sanitized.routing.generationEndpointID)
        XCTAssertNil(sanitized.decisionProviders[1].fallbackEndpointID)
    }

    func testFailuresAreTypedAndRecorded() async throws {
        let transport = FakeModelTransport(status: 429, json: #"{"error":{"type":"rate_limit_error"}}"#, headers: ["retry-after": "20"])
        let store = ModelUsageStateStore(homeDirectory: home.path)
        let gate = gateway(Holder(ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: false)), transport: transport, store: store)
        let result = await gate.generate(prompt, purpose: purpose)
        XCTAssertEqual(result.error, .rateLimited(retryAfter: 20))
        let usage = await gate.usageSnapshot()
        XCTAssertEqual(usage.requests, 1, "a failed request still counts")
        XCTAssertEqual(usage.lastError?.category, "rateLimited")
        XCTAssertEqual(usage.lastError?.use, "generation")
        XCTAssertEqual(store.load().value?.lastError?.category, "rateLimited")
    }

    // MARK: - Budget

    func testRequestBudgetRefusesForTheRestOfTheDayThenResets() async throws {
        let clock = ModelTestClock(Date(timeIntervalSince1970: 1_800_000_000)) // 2027-01-15 08:00 UTC
        let transport = FakeModelTransport(json: ModelFixtures.openAIChatOK)
        let budget = ModelBudgetSettings(dailyRequestLimit: 2, dailyTokenLimit: 1_000_000)
        let gate = gateway(Holder(ModelGatewayEnvironment(settings: settings(budget: budget), privacyModeEnabled: false)), transport: transport, clock: clock)

        for _ in 0..<2 {
            let ok = await gate.generate(prompt, purpose: purpose)
            XCTAssertNotNil(ok.value)
        }
        let refused = await gate.generate(prompt, purpose: purpose)
        XCTAssertEqual(refused.unavailableReason, .budgetExhausted(.requests))
        XCTAssertEqual(transport.requests.count, 2)
        var usage = await gate.usageSnapshot()
        XCTAssertEqual(usage.requests, 2)
        XCTAssertEqual(usage.tokens, 34)
        XCTAssertEqual(usage.refusedByBudget, 1)

        // A connection test is counted but not refused.
        let test = await gate.testGenerativeEndpoint(id: "gen-1")
        XCTAssertEqual(test.outcome, .succeeded)
        XCTAssertEqual(transport.requests.count, 3)

        clock.advance(by: 24 * 60 * 60)
        usage = await gate.usageSnapshot()
        XCTAssertEqual(usage.requests, 0, "a new local day starts from zero")
        XCTAssertEqual(usage.tokens, 0)
        let again = await gate.generate(prompt, purpose: purpose)
        XCTAssertNotNil(again.value)
    }

    func testTokenBudgetRefusesOnceSpent() async {
        let transport = FakeModelTransport(json: ModelFixtures.openAIChatOK) // 17 tokens per call
        let budget = ModelBudgetSettings(dailyRequestLimit: 100, dailyTokenLimit: 1_000)
        var config = settings(budget: budget)
        config.budget.dailyTokenLimit = 1_000
        let holder = Holder(ModelGatewayEnvironment(settings: config, privacyModeEnabled: false))
        let gate = gateway(holder, transport: transport)
        _ = await gate.generate(prompt, purpose: purpose)
        // Lower the limit below what was spent; the next call is refused.
        holder.env.settings.budget = ModelBudgetSettings(dailyRequestLimit: 100, dailyTokenLimit: 1_000)
        let stateBefore = await gate.usageSnapshot()
        XCTAssertEqual(stateBefore.tokens, 17)

        let exhaustedTransport = FakeModelTransport(json: ModelFixtures.openAIChatOK)
        let store = ModelUsageStateStore(homeDirectory: home.path)
        store.save(ModelUsageState(day: ModelUsageState.dayKey(for: Date(timeIntervalSince1970: 1_800_000_000), timeZone: TimeZone(identifier: "UTC")!), requests: 1, tokens: 5_000))
        let spent = gateway(holder, transport: exhaustedTransport, store: ModelUsageStateStore(homeDirectory: home.path))
        let refused = await spent.generate(prompt, purpose: purpose)
        XCTAssertEqual(refused.unavailableReason, .budgetExhausted(.tokens))
        XCTAssertTrue(exhaustedTransport.requests.isEmpty)
    }

    func testConcurrencyLimitIsHonoured() async {
        final class Gauge: @unchecked Sendable {
            let lock = NSLock()
            var current = 0
            var peak = 0
            func enter() { lock.lock(); current += 1; peak = max(peak, current); lock.unlock() }
            func leave() { lock.lock(); current -= 1; lock.unlock() }
        }
        let gauge = Gauge()
        let transport = FakeModelTransport { _ in
            gauge.enter()
            try? await Task.sleep(for: .milliseconds(40))
            gauge.leave()
            return ModelHTTPResponse(status: 200, body: Data(ModelFixtures.openAIChatOK.utf8))
        }
        let budget = ModelBudgetSettings(dailyRequestLimit: 100, dailyTokenLimit: 1_000_000, maxConcurrentRequests: 2)
        let gate = gateway(Holder(ModelGatewayEnvironment(settings: settings(budget: budget), privacyModeEnabled: false)), transport: transport)
        let prompt = self.prompt
        let purpose = self.purpose
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask { _ = await gate.generate(prompt, purpose: purpose) }
            }
        }
        XCTAssertEqual(transport.requests.count, 6)
        XCTAssertLessThanOrEqual(gauge.peak, 2)
    }

    func testBudgetIsClampedToSaneRanges() {
        let clamped = ModelBudgetSettings(dailyRequestLimit: -5, dailyTokenLimit: 0, maxConcurrentRequests: 99, requestTimeoutSeconds: 1).clamped
        XCTAssertEqual(clamped.dailyRequestLimit, 1)
        XCTAssertEqual(clamped.dailyTokenLimit, 1_000)
        XCTAssertEqual(clamped.maxConcurrentRequests, 8)
        XCTAssertEqual(clamped.requestTimeoutSeconds, 5)
        XCTAssertEqual(ModelBudgetSettings.default.requestTimeoutSeconds, 30)
    }

    func testTimeoutSettingReachesTheTransport() async {
        let transport = FakeModelTransport(json: ModelFixtures.openAIChatOK)
        let budget = ModelBudgetSettings(requestTimeoutSeconds: 45)
        _ = await gateway(Holder(ModelGatewayEnvironment(settings: settings(budget: budget), privacyModeEnabled: false)), transport: transport)
            .generate(prompt, purpose: purpose)
        XCTAssertEqual(transport.timeouts, [45])
    }

    func testCancellationIsReportedAndNotRecordedAsAnError() async {
        let transport = FakeModelTransport { _ in throw ModelCallError.cancelled }
        let gate = gateway(Holder(ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: false)), transport: transport)
        let result = await gate.generate(prompt, purpose: purpose)
        XCTAssertEqual(result.error, .cancelled)
        let usage = await gate.usageSnapshot()
        XCTAssertNil(usage.lastError)
    }

    // MARK: - State file

    func testUnchangedStateIsNotRewritten() async throws {
        let store = ModelUsageStateStore(homeDirectory: home.path)
        let gate = gateway(Holder(ModelGatewayEnvironment(settings: .default, privacyModeEnabled: false)), store: store)
        _ = await gate.usageSnapshot()
        let afterFirst = store.writeCount
        for _ in 0..<5 {
            _ = await gate.usageSnapshot()
            _ = await gate.generate(prompt, purpose: purpose) // refused: .disabled, changes nothing
        }
        XCTAssertEqual(store.writeCount, afterFirst, "nothing changed, nothing written")

        let direct = ModelUsageStateStore(homeDirectory: home.path)
        let state = ModelUsageState(day: "2027-01-15", requests: 3)
        direct.save(state)
        direct.save(state)
        XCTAssertEqual(direct.writeCount, 1)
        XCTAssertEqual(direct.load().value, state)
        let attributes = try FileManager.default.attributesOfItem(atPath: direct.url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertTrue(direct.url.path.hasPrefix(home.path), "the state file lives under the injected home")
        XCTAssertEqual(direct.url.lastPathComponent, "model_usage.json")
    }

    // MARK: - Secrets and content never leak

    func testKeyAndContentNeverReachLogsErrorsStateOrSettings() async throws {
        let logs = LogCollector()
        let store = ModelUsageStateStore(homeDirectory: home.path)
        let holder = Holder(ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: false))

        // One success, one server error that echoes the key, one decision.
        let echo = FakeModelTransport(status: 401, json: #"{"error":{"message":"bad key \#(syntheticModelKey) for USER-PROMPT-MARKER"}}"#)
        let ok = FakeModelTransport(json: ModelFixtures.openAIChatOK)
        let failed = await gateway(holder, transport: echo, logs: logs, store: store).generate(prompt, purpose: purpose)
        let succeeded = await gateway(holder, transport: ok, logs: logs, store: store).generate(prompt, purpose: purpose)
        let tested = await gateway(holder, transport: echo, logs: logs, store: store).testGenerativeEndpoint(id: "gen-1")
        XCTAssertEqual(failed.error, .authentication)
        XCTAssertNotNil(succeeded.value)
        XCTAssertEqual(tested.outcome, .failed(.authentication))

        // The key did go where it belongs.
        XCTAssertEqual(ok.requests.first?.headers["Authorization"], "Bearer \(syntheticModelKey)")

        let secrets = [syntheticModelKey, "USER-PROMPT-MARKER", "SYSTEM-TEXT-MARKER", "Hello from OpenAI"]
        XCTAssertFalse(logs.lines.isEmpty)
        for line in logs.lines {
            for secret in secrets {
                XCTAssertFalse(line.contains(secret), "log line leaks \(secret): \(line)")
            }
        }
        for text in [String(describing: failed), failed.error?.localizedDescription ?? "", String(describing: tested)] {
            XCTAssertFalse(text.contains(syntheticModelKey))
            XCTAssertFalse(text.contains("USER-PROMPT-MARKER"))
        }
        let stateText = try String(contentsOf: store.url, encoding: .utf8)
        for secret in secrets {
            XCTAssertFalse(stateText.contains(secret), "state file leaks \(secret)")
        }
        // Nothing else was written beside the state file and its last good
        // generation, and the backup carries no content either.
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let written = try FileManager.default.contentsOfDirectory(atPath: base.path)
        XCTAssertTrue(Set(written).isSubset(of: ["model_usage.json", "model_usage.json.bak"]), "\(written)")
        if written.contains("model_usage.json.bak") {
            let backup = try String(contentsOf: base.appendingPathComponent("model_usage.json.bak"), encoding: .utf8)
            for secret in secrets { XCTAssertFalse(backup.contains(secret)) }
        }

        // Encoded settings carry the presence flag, never the key.
        var app = AppSettings.default
        app.modelEndpoints = settings()
        let encoded = String(data: try JSONEncoder().encode(app), encoding: .utf8) ?? ""
        XCTAssertFalse(encoded.contains(syntheticModelKey))
        XCTAssertTrue(encoded.contains("\"apiKeyPresent\":true"))
    }

    func testLogLineCarriesOnlyIdentifiersAndCounts() async {
        let logs = LogCollector()
        let gate = gateway(Holder(ModelGatewayEnvironment(settings: settings(), privacyModeEnabled: false)), logs: logs)
        _ = await gate.generate(prompt, purpose: ModelCallPurpose(purpose: "memory.summarize", dataClass: .memoryNote))
        let line = logs.lines.last ?? ""
        XCTAssertTrue(line.hasPrefix("model.generation purpose=memory.summarize class=memoryNote provider=openai-chat outcome=ok ms="), line)
        XCTAssertTrue(line.hasSuffix("tokens=17"), line)
        XCTAssertFalse(line.contains("llm.example.com"), "no endpoint URL in logs")
    }

    // MARK: - Settings persistence

    func testSettingsRoundTripAndTolerateJunk() throws {
        var app = AppSettings.default
        app.modelEndpoints = settings()
        let data = try JSONEncoder().encode(app)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(decoded.modelEndpoints, settings())

        let junk = Data(#"{"modelEndpoints":{"enabled":"yes","permittedDataClasses":["memoryNote","fromTheFuture"],"generativeEndpoints":[{"id":"x"},{"id":"g","name":"n","wireProtocol":"openai-chat","baseURL":"https://a.example","modelID":"m","apiKeyPresent":false}],"budget":{"dailyRequestLimit":999999999}}}"#.utf8)
        let tolerant = try JSONDecoder().decode(AppSettings.self, from: junk)
        XCTAssertFalse(tolerant.modelEndpoints.enabled, "an unreadable switch is off")
        XCTAssertEqual(tolerant.modelEndpoints.permittedDataClasses, [.memoryNote])
        XCTAssertEqual(tolerant.modelEndpoints.generativeEndpoints.map(\.id), ["g"])
        XCTAssertEqual(tolerant.modelEndpoints.budget.dailyRequestLimit, ModelBudgetSettings.requestLimitRange.upperBound)

        let missing = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(missing.modelEndpoints, .default)
    }

    func testCredentialOwnersMapToDistinctVaultAccounts() {
        XCTAssertEqual(ModelCredentialOwner.generative(id: "abc").account, "generative.abc")
        XCTAssertEqual(ModelCredentialOwner.decision(id: "abc").account, "decision.abc")
        XCTAssertEqual(ModelCredentialOwner.generative(id: "../x").account, "generative.x")
        XCTAssertEqual(ModelEndpointCredentialStore.service, "com.astroqore.VibeBar.model-endpoints")
    }
}
