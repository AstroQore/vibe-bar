import Foundation

/// What the gateway reads, fresh, on every call: the user's model settings
/// and the privacy switch. A provider closure rather than a copy so a change
/// in Settings applies to the very next call.
public struct ModelGatewayEnvironment: Equatable, Sendable {
    public var settings: ModelEndpointSettings
    /// `CostDataSettings.privacyModeEnabled`. While on, nothing is sent.
    public var privacyModeEnabled: Bool

    public init(settings: ModelEndpointSettings, privacyModeEnabled: Bool) {
        self.settings = settings
        self.privacyModeEnabled = privacyModeEnabled
    }
}

/// The one code path that sends anything to a model endpoint.
///
/// Every caller goes through `generate(_:purpose:)` or `decide(_:purpose:)`
/// and gets a `ModelResult` back — never a thrown error, so the "off" state
/// cannot leak into a view as a failure. Before a byte leaves the Mac, in
/// this order:
///
/// 1. demo mode → `.unavailable(.demoMode)`;
/// 2. privacy mode → `.unavailable(.privacyMode)`;
/// 3. master switch off → `.unavailable(.disabled)`;
/// 4. the caller's `dataClass` not permitted → `.unavailable(.notPermitted)`;
/// 5. no provider routed for the use → `.unavailable(.notConfigured)`;
/// 6. a base URL the policy refuses, or an empty model id →
///    `.unavailable(.invalidConfiguration)`;
/// 7. no key stored (loopback endpoints excepted) → `.unavailable(.missingAPIKey)`,
///    or `.credentialUnavailable` when the vault could not be read;
/// 8. per HTTP request: a concurrency slot, then the day's request and token
///    budgets → `.unavailable(.budgetExhausted)`.
///
/// It records counts, the last error's category and nothing else
/// (`ModelUsageState`), and logs one sanitized line per call — purpose,
/// data class, provider kind, outcome, elapsed time, token count. Prompts,
/// responses and keys are never logged or written to disk.
///
/// It is an actor, so all of this runs off the main thread; a view triggers
/// it from a button action's `Task`, never from `body`.
public actor ModelGateway {
    public typealias EnvironmentProvider = @Sendable () -> ModelGatewayEnvironment

    private let environment: EnvironmentProvider
    private let keys: ModelAPIKeyStore
    private let transport: ModelHTTPTransport
    private let usageStore: ModelUsageStateStore?
    private let isDemoMode: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let timeZone: TimeZone
    private let logSink: @Sendable (String) -> Void

    private var usage: ModelUsageState?
    private var inFlight = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(
        environment: @escaping EnvironmentProvider,
        keys: ModelAPIKeyStore = ModelEndpointCredentialStore(),
        transport: ModelHTTPTransport = URLSessionModelTransport(),
        usageStore: ModelUsageStateStore? = ModelUsageStateStore(),
        isDemoMode: @escaping @Sendable () -> Bool = { DemoMode.isEnabled },
        now: @escaping @Sendable () -> Date = { Date() },
        timeZone: TimeZone = .current,
        logSink: @escaping @Sendable (String) -> Void = { SafeLog.net($0) }
    ) {
        self.environment = environment
        self.keys = keys
        self.transport = transport
        self.usageStore = usageStore
        self.isDemoMode = isDemoMode
        self.now = now
        self.timeZone = timeZone
        self.logSink = logSink
    }

    // MARK: - Public calls

    /// Generates text with the endpoint routed for `generation`.
    public func generate(_ request: GenerationRequest, purpose: ModelCallPurpose) async -> ModelResult<GenerationResult> {
        let started = ContinuousClock.now
        let env = environment()
        if let reason = gateReason(env: env, use: .generation, dataClass: purpose.dataClass) {
            return finish(.unavailable(reason), use: .generation, purpose: purpose, kind: nil, started: started)
        }
        guard let endpoint = env.settings.generativeEndpoint(id: env.settings.routing.generationEndpointID) else {
            return finish(.unavailable(.notConfigured), use: .generation, purpose: purpose, kind: nil, started: started)
        }
        let client: HTTPGenerativeModelClient
        switch makeGenerativeClient(endpoint, settings: env.settings, isTest: false) {
        case let .success(made): client = made
        case let .failure(reason):
            return finish(.unavailable(reason), use: .generation, purpose: purpose, kind: endpoint.wireProtocol.rawValue, started: started)
        }
        let result: ModelResult<GenerationResult>
        do {
            let value = try await client.generate(request)
            charge(tokens: value.usage?.total)
            result = .success(value)
        } catch {
            result = failure(from: error, use: ModelUse.generation.rawValue)
        }
        return finish(result, use: .generation, purpose: purpose, kind: endpoint.wireProtocol.rawValue, started: started)
    }

    /// Answers `request`'s questions with the provider routed for `decision`.
    public func decide(_ request: DecisionRequest, purpose: ModelCallPurpose) async -> ModelResult<DecisionResponse> {
        let started = ContinuousClock.now
        let env = environment()
        if let reason = gateReason(env: env, use: .decision, dataClass: purpose.dataClass) {
            return finish(.unavailable(reason), use: .decision, purpose: purpose, kind: nil, started: started)
        }
        guard let provider = env.settings.decisionProvider(id: env.settings.routing.decisionProviderID) else {
            return finish(.unavailable(.notConfigured), use: .decision, purpose: purpose, kind: nil, started: started)
        }
        do {
            try request.validate()
        } catch {
            return finish(failure(from: error, use: ModelUse.decision.rawValue), use: .decision, purpose: purpose, kind: provider.kind.rawValue, started: started)
        }
        let adapter: DecisionModelAdapter
        switch makeDecisionAdapter(provider, settings: env.settings, isTest: false) {
        case let .success(made): adapter = made
        case let .failure(reason):
            return finish(.unavailable(reason), use: .decision, purpose: purpose, kind: provider.kind.rawValue, started: started)
        }
        let result: ModelResult<DecisionResponse>
        do {
            let value = try await adapter.decide(request)
            charge(tokens: value.usage?.total)
            result = .success(value)
        } catch {
            result = failure(from: error, use: ModelUse.decision.rawValue)
        }
        return finish(result, use: .decision, purpose: purpose, kind: provider.kind.rawValue, started: started)
    }

    /// Cheap pre-check a caller can make before building a request: the
    /// first reason a call for `use` with `dataClass` would be refused, or
    /// `nil` when it would be attempted. Reads no key and sends nothing.
    public func availability(for use: ModelUse, dataClass: ModelDataClass) -> ModelUnavailableReason? {
        let env = environment()
        if let reason = gateReason(env: env, use: use, dataClass: dataClass) { return reason }
        switch use {
        case .generation:
            return env.settings.generativeEndpoint(id: env.settings.routing.generationEndpointID) == nil ? .notConfigured : nil
        case .decision:
            return env.settings.decisionProvider(id: env.settings.routing.decisionProviderID) == nil ? .notConfigured : nil
        }
    }

    /// Today's counters (rolled over if the day changed since the last call).
    public func usageSnapshot() -> ModelUsageState {
        currentUsage()
    }

    // MARK: - Connection tests

    /// The fixed, data-free prompt a generative test sends.
    public static let connectionTestPrompt = "Reply with the single word OK."
    /// The fixed, data-free request a decision test sends.
    public static let connectionTestDecision = DecisionRequest(
        state: .string("Connection test."),
        questions: [.noul("connection_test", "Is the state a short connection test message?")]
    )

    /// Sends the minimal request to the generative endpoint `id`. Allowed
    /// while the master switch is off and regardless of data-class
    /// permissions — it carries no user data — but not in privacy mode, and
    /// simulated in demo mode. It counts against the day's request budget
    /// without being refused by it.
    public func testGenerativeEndpoint(id: String) async -> ModelConnectionTestResult {
        let started = ContinuousClock.now
        let env = environment()
        if isDemoMode() {
            return ModelConnectionTestResult(outcome: .succeeded, elapsed: 0, simulated: true)
        }
        if env.privacyModeEnabled {
            return ModelConnectionTestResult(outcome: .unavailable(.privacyMode), elapsed: 0)
        }
        guard let endpoint = env.settings.generativeEndpoint(id: id) else {
            return ModelConnectionTestResult(outcome: .unavailable(.notConfigured), elapsed: 0)
        }
        let client: HTTPGenerativeModelClient
        switch makeGenerativeClient(endpoint, settings: env.settings, isTest: true) {
        case let .success(made): client = made
        case let .failure(reason): return ModelConnectionTestResult(outcome: .unavailable(reason), elapsed: 0)
        }
        let outcome: ModelConnectionTestResult.Outcome
        do {
            let value = try await client.generate(system: nil, user: Self.connectionTestPrompt, maxOutputTokens: 32)
            charge(tokens: value.usage?.total)
            outcome = .succeeded
        } catch {
            outcome = testOutcome(from: error)
        }
        let elapsed = Self.seconds(since: started)
        log(use: "test", purpose: "settings.testConnection", dataClass: nil, kind: endpoint.wireProtocol.rawValue, outcome: Self.code(outcome), elapsed: elapsed, tokens: nil)
        return ModelConnectionTestResult(outcome: outcome, elapsed: elapsed)
    }

    /// As `testGenerativeEndpoint(id:)`, for the decision provider `id`.
    public func testDecisionProvider(id: String) async -> ModelConnectionTestResult {
        let started = ContinuousClock.now
        let env = environment()
        if isDemoMode() {
            return ModelConnectionTestResult(outcome: .succeeded, elapsed: 0, simulated: true)
        }
        if env.privacyModeEnabled {
            return ModelConnectionTestResult(outcome: .unavailable(.privacyMode), elapsed: 0)
        }
        guard let provider = env.settings.decisionProvider(id: id) else {
            return ModelConnectionTestResult(outcome: .unavailable(.notConfigured), elapsed: 0)
        }
        let adapter: DecisionModelAdapter
        switch makeDecisionAdapter(provider, settings: env.settings, isTest: true) {
        case let .success(made): adapter = made
        case let .failure(reason): return ModelConnectionTestResult(outcome: .unavailable(reason), elapsed: 0)
        }
        let outcome: ModelConnectionTestResult.Outcome
        do {
            let value = try await adapter.decide(Self.connectionTestDecision)
            charge(tokens: value.usage?.total)
            outcome = value.answers.isEmpty ? .failed(.invalidResponse) : .succeeded
        } catch {
            outcome = testOutcome(from: error)
        }
        let elapsed = Self.seconds(since: started)
        log(use: "test", purpose: "settings.testConnection", dataClass: nil, kind: provider.kind.rawValue, outcome: Self.code(outcome), elapsed: elapsed, tokens: nil)
        return ModelConnectionTestResult(outcome: outcome, elapsed: elapsed)
    }

    // MARK: - Gates

    private func gateReason(env: ModelGatewayEnvironment, use: ModelUse, dataClass: ModelDataClass) -> ModelUnavailableReason? {
        if isDemoMode() { return .demoMode }
        if env.privacyModeEnabled { return .privacyMode }
        if !env.settings.enabled { return .disabled }
        if !env.settings.permittedDataClasses.contains(dataClass) { return .notPermitted }
        return nil
    }

    private enum Made<T> {
        case success(T)
        case failure(ModelUnavailableReason)
    }

    private func apiKey(for owner: ModelCredentialOwner, baseURL: String) -> Made<String> {
        switch keys.probe(owner) {
        case let .key(key):
            return .success(key)
        case .missing:
            // A model server on this Mac usually has no key at all.
            return ModelEndpointURLPolicy.isLoopback(baseURL: baseURL) ? .success("") : .failure(.missingAPIKey)
        case .unavailable:
            return .failure(.credentialUnavailable)
        }
    }

    private func makeGenerativeClient(
        _ endpoint: GenerativeEndpointConfig,
        settings: ModelEndpointSettings,
        isTest: Bool
    ) -> Made<HTTPGenerativeModelClient> {
        guard (try? ModelEndpointURLPolicy.validatedBaseURL(endpoint.baseURL)) != nil,
              !endpoint.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return .failure(.invalidConfiguration) }
        let key: String
        switch apiKey(for: .generative(id: endpoint.id), baseURL: endpoint.baseURL) {
        case let .success(value): key = value
        case let .failure(reason): return .failure(reason)
        }
        do {
            return .success(try HTTPGenerativeModelClient(
                wireProtocol: endpoint.wireProtocol,
                baseURL: endpoint.baseURL,
                modelID: endpoint.modelID,
                apiKey: key,
                transport: MeteredTransport(gateway: self, base: transport, isTest: isTest),
                timeout: TimeInterval(settings.budget.clamped.requestTimeoutSeconds)
            ))
        } catch {
            return .failure(.invalidConfiguration)
        }
    }

    private func makeDecisionAdapter(
        _ provider: DecisionProviderConfig,
        settings: ModelEndpointSettings,
        isTest: Bool
    ) -> Made<DecisionModelAdapter> {
        if provider.kind == .generativeFallback {
            guard let endpoint = settings.generativeEndpoint(id: provider.fallbackEndpointID) else {
                return .failure(.notConfigured)
            }
            switch makeGenerativeClient(endpoint, settings: settings, isTest: isTest) {
            case let .success(client): return .success(GenerativeFallbackDecisionAdapter(client: client))
            case let .failure(reason): return .failure(reason)
            }
        }
        guard (try? ModelEndpointURLPolicy.validatedBaseURL(provider.baseURL)) != nil,
              !provider.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return .failure(.invalidConfiguration) }
        let key: String
        switch apiKey(for: .decision(id: provider.id), baseURL: provider.baseURL) {
        case let .success(value): key = value
        case let .failure(reason): return .failure(reason)
        }
        let endpoint: DecisionHTTPEndpoint
        do {
            endpoint = try DecisionHTTPEndpoint(
                baseURL: provider.baseURL,
                modelID: provider.modelID,
                apiKey: key,
                transport: MeteredTransport(gateway: self, base: transport, isTest: isTest),
                timeout: TimeInterval(settings.budget.clamped.requestTimeoutSeconds)
            )
        } catch {
            return .failure(.invalidConfiguration)
        }
        switch provider.kind {
        case .typeSafe: return .success(TypeSafeDecisionAdapter(endpoint: endpoint))
        case .openAIDecisions: return .success(OpenAIDecisionsAdapter(endpoint: endpoint))
        case .geminiDecisions: return .success(GeminiDecisionsAdapter(endpoint: endpoint))
        case .generativeFallback: return .failure(.notConfigured)
        }
    }

    // MARK: - Budget and concurrency

    /// Thrown by `MeteredTransport` when a request may not be sent. Never
    /// escapes the gateway.
    struct BudgetRefusal: Error {
        let kind: ModelBudgetKind
    }

    /// Takes a concurrency slot, then charges one request against the day's
    /// budget. A test is counted but never refused.
    fileprivate func beginRequest(isTest: Bool) async throws {
        await acquireSlot()
        let budget = environment().settings.budget.clamped
        var state = currentUsage()
        if !isTest {
            let refusal: ModelBudgetKind?
            if state.requests >= budget.dailyRequestLimit {
                refusal = .requests
            } else if state.tokens >= budget.dailyTokenLimit {
                refusal = .tokens
            } else {
                refusal = nil
            }
            if let refusal {
                state.refusedByBudget += 1
                store(state)
                releaseSlot()
                throw BudgetRefusal(kind: refusal)
            }
        }
        state.requests += 1
        store(state)
    }

    fileprivate func endRequest() {
        releaseSlot()
    }

    private func acquireSlot() async {
        let limit = environment().settings.budget.clamped.maxConcurrentRequests
        if inFlight < limit {
            inFlight += 1
            return
        }
        // The slot is handed over by `releaseSlot`, so `inFlight` already
        // counts this request when the continuation resumes.
        await withCheckedContinuation { waiters.append($0) }
    }

    private func releaseSlot() {
        if !waiters.isEmpty {
            waiters.removeFirst().resume()
        } else {
            inFlight = max(0, inFlight - 1)
        }
    }

    private func charge(tokens: Int?) {
        guard let tokens, tokens > 0 else { return }
        var state = currentUsage()
        state.tokens += tokens
        store(state)
    }

    private func currentUsage() -> ModelUsageState {
        let today = ModelUsageState.dayKey(for: now(), timeZone: timeZone)
        if usage == nil {
            usage = usageStore?.load() ?? ModelUsageState(day: today)
        }
        let rolled = usage!.rolledOver(to: today)
        if rolled != usage { store(rolled) }
        return rolled
    }

    private func store(_ state: ModelUsageState) {
        usage = state
        usageStore?.save(state)
    }

    private func recordError(_ error: ModelCallError, use: String) {
        var state = currentUsage()
        state.lastError = ModelUsageState.LastError(category: error.category, status: error.status, at: now(), use: use)
        store(state)
    }

    // MARK: - Outcomes

    private func failure<T>(from error: Error, use: String) -> ModelResult<T> {
        if let refusal = error as? BudgetRefusal {
            return .unavailable(.budgetExhausted(refusal.kind))
        }
        let mapped: ModelCallError
        if let modelError = error as? ModelCallError {
            mapped = modelError
        } else if error is CancellationError {
            mapped = .cancelled
        } else {
            mapped = .network
        }
        if mapped != .cancelled { recordError(mapped, use: use) }
        return .failed(mapped)
    }

    private func testOutcome(from error: Error) -> ModelConnectionTestResult.Outcome {
        let result: ModelResult<Bool> = failure(from: error, use: "test")
        switch result {
        case let .unavailable(reason): return .unavailable(reason)
        case let .failed(error): return .failed(error)
        case .success: return .succeeded
        }
    }

    private func finish<T>(
        _ result: ModelResult<T>,
        use: ModelUse,
        purpose: ModelCallPurpose,
        kind: String?,
        started: ContinuousClock.Instant
    ) -> ModelResult<T> {
        let code: String
        var tokens: Int?
        switch result {
        case let .success(value):
            code = "ok"
            if let generation = value as? GenerationResult { tokens = generation.usage?.total }
            if let decision = value as? DecisionResponse { tokens = decision.usage?.total }
        case let .unavailable(reason): code = "unavailable.\(reason.code)"
        case let .failed(error): code = "failed.\(error.category)"
        }
        log(use: use.rawValue, purpose: purpose.purpose, dataClass: purpose.dataClass, kind: kind, outcome: code, elapsed: Self.seconds(since: started), tokens: tokens)
        return result
    }

    /// The only log line the model layer writes. Every field is an
    /// identifier or a number; `purpose` is caller-supplied, so it is
    /// sanitized like any other string from outside this file.
    private func log(use: String, purpose: String, dataClass: ModelDataClass?, kind: String?, outcome: String, elapsed: TimeInterval, tokens: Int?) {
        let ms = Int((elapsed * 1000).rounded())
        logSink(
            "model.\(use) purpose=\(SafeLog.sanitize(String(purpose.prefix(64)))) class=\(dataClass?.rawValue ?? "-") "
                + "provider=\(kind ?? "-") outcome=\(outcome) ms=\(ms) tokens=\(tokens.map(String.init) ?? "-")"
        )
    }

    private static func code(_ outcome: ModelConnectionTestResult.Outcome) -> String {
        switch outcome {
        case .succeeded: "ok"
        case let .unavailable(reason): "unavailable.\(reason.code)"
        case let .failed(error): "failed.\(error.category)"
        }
    }

    private static func seconds(since start: ContinuousClock.Instant) -> TimeInterval {
        let duration = ContinuousClock.now - start
        return Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

/// Wraps the real transport so every HTTP request — including each of the
/// generative fallback's per-question requests — takes a concurrency slot
/// and is charged against the day's budget before it is sent.
struct MeteredTransport: ModelHTTPTransport {
    let gateway: ModelGateway
    let base: ModelHTTPTransport
    let isTest: Bool

    func send(_ request: ModelHTTPRequest, timeout: TimeInterval, maxResponseBytes: Int) async throws -> ModelHTTPResponse {
        try await gateway.beginRequest(isTest: isTest)
        do {
            let response = try await base.send(request, timeout: timeout, maxResponseBytes: maxResponseBytes)
            await gateway.endRequest()
            return response
        } catch {
            await gateway.endRequest()
            throw error
        }
    }
}

/// A lock-protected copy of what the gateway reads, kept current by the app
/// on every settings change so the gateway never reaches into the main
/// actor. Starts at the safe answer: everything off.
public final class ModelGatewayEnvironmentBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current = ModelGatewayEnvironment(settings: .default, privacyModeEnabled: false)

    public init() {}

    public var value: ModelGatewayEnvironment {
        get {
            lock.lock()
            defer { lock.unlock() }
            return current
        }
        set {
            lock.lock()
            current = newValue
            lock.unlock()
        }
    }
}
