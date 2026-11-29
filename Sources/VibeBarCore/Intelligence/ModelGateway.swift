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
/// 8. per HTTP request: a concurrency slot; then, with the slot held, steps
///    1–5 again against the current settings (and the route must still
///    point at the same endpoint, URL and model) — so a call that waited in
///    the queue while the user turned something off is not sent — then the
///    day's request and token budgets → `.unavailable(.budgetExhausted)`.
///    Each response's tokens are charged the moment it returns, before the
///    next queued request is checked.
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
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    /// Set to the local day on which `model_usage.json` was found but could
    /// not be read. Budgeted calls are refused for the rest of that day —
    /// the day's counts are unknown, and starting from zero would hand out
    /// a fresh budget — and nothing is written over the file.
    private var usageUnreadableDay: String?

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
        switch makeGenerativeClient(endpoint, settings: env.settings, origin: .call(.generation, purpose.dataClass), target: .generative(endpoint)) {
        case let .success(made): client = made
        case let .failure(reason):
            return finish(.unavailable(reason), use: .generation, purpose: purpose, kind: endpoint.wireProtocol.rawValue, started: started)
        }
        let result: ModelResult<GenerationResult>
        do {
            let value = try await client.generate(request)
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
        switch makeDecisionAdapter(provider, settings: env.settings, origin: .call(.decision, purpose.dataClass)) {
        case let .success(made): adapter = made
        case let .failure(reason):
            return finish(.unavailable(reason), use: .decision, purpose: purpose, kind: provider.kind.rawValue, started: started)
        }
        let result: ModelResult<DecisionResponse>
        do {
            let value = try await adapter.decide(request)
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
        switch makeGenerativeClient(endpoint, settings: env.settings, origin: .test, target: .generative(endpoint)) {
        case let .success(made): client = made
        case let .failure(reason): return ModelConnectionTestResult(outcome: .unavailable(reason), elapsed: 0)
        }
        let outcome: ModelConnectionTestResult.Outcome
        do {
            _ = try await client.generate(system: nil, user: Self.connectionTestPrompt, maxOutputTokens: 32)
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
        switch makeDecisionAdapter(provider, settings: env.settings, origin: .test) {
        case let .success(made): adapter = made
        case let .failure(reason): return ModelConnectionTestResult(outcome: .unavailable(reason), elapsed: 0)
        }
        let outcome: ModelConnectionTestResult.Outcome
        do {
            let value = try await adapter.decide(Self.connectionTestDecision)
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
        origin: ModelRequestTicket.Origin,
        target: ModelRequestTicket.Target
    ) -> Made<HTTPGenerativeModelClient> {
        guard (try? ModelEndpointURLPolicy.validatedBaseURL(endpoint.baseURL)) != nil,
              !endpoint.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return .failure(.invalidConfiguration) }
        // Presence only: a call without a key is refused before it queues.
        // The key itself is read per request, after the slot is held.
        if case let .failure(reason) = apiKey(for: .generative(id: endpoint.id), baseURL: endpoint.baseURL) {
            return .failure(reason)
        }
        do {
            return .success(try HTTPGenerativeModelClient(
                wireProtocol: endpoint.wireProtocol,
                baseURL: endpoint.baseURL,
                modelID: endpoint.modelID,
                apiKey: "",
                transport: MeteredTransport(gateway: self, base: transport, ticket: ModelRequestTicket(
                    origin: origin,
                    target: target,
                    credential: .generative(id: endpoint.id),
                    baseURL: endpoint.baseURL,
                    authHeader: ModelAuthHeader(for: endpoint.wireProtocol),
                    usage: { [wire = endpoint.wireProtocol] body in
                        HTTPGenerativeModelClient.usage(wireProtocol: wire, body: body)?.total
                    }
                )),
                timeout: timeout(for: origin, settings: settings)
            ))
        } catch {
            return .failure(.invalidConfiguration)
        }
    }

    private func makeDecisionAdapter(
        _ provider: DecisionProviderConfig,
        settings: ModelEndpointSettings,
        origin: ModelRequestTicket.Origin
    ) -> Made<DecisionModelAdapter> {
        if provider.kind == .generativeFallback {
            guard let endpoint = settings.generativeEndpoint(id: provider.fallbackEndpointID) else {
                return .failure(.notConfigured)
            }
            switch makeGenerativeClient(endpoint, settings: settings, origin: origin, target: .decision(provider, fallback: endpoint)) {
            case let .success(client): return .success(GenerativeFallbackDecisionAdapter(client: client))
            case let .failure(reason): return .failure(reason)
            }
        }
        guard (try? ModelEndpointURLPolicy.validatedBaseURL(provider.baseURL)) != nil,
              !provider.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return .failure(.invalidConfiguration) }
        if case let .failure(reason) = apiKey(for: .decision(id: provider.id), baseURL: provider.baseURL) {
            return .failure(reason)
        }
        let endpoint: DecisionHTTPEndpoint
        do {
            endpoint = try DecisionHTTPEndpoint(
                baseURL: provider.baseURL,
                modelID: provider.modelID,
                apiKey: "",
                transport: MeteredTransport(gateway: self, base: transport, ticket: ModelRequestTicket(
                    origin: origin,
                    target: .decision(provider, fallback: nil),
                    credential: .decision(id: provider.id),
                    baseURL: provider.baseURL,
                    authHeader: ModelAuthHeader(for: provider.kind),
                    usage: { [kind = provider.kind] body in Self.decisionUsage(kind: kind, body: body) }
                )),
                timeout: timeout(for: origin, settings: settings)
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

    /// A connection test's fixed ceiling. It does not use the timeout the
    /// user set for real calls (up to five minutes): a test answers "does
    /// this endpoint work", and a person is watching a spinner.
    public static let connectionTestTimeout: TimeInterval = 30

    private func timeout(for origin: ModelRequestTicket.Origin, settings: ModelEndpointSettings) -> TimeInterval {
        if case .test = origin { return Self.connectionTestTimeout }
        return TimeInterval(settings.budget.clamped.requestTimeoutSeconds)
    }

    // MARK: - Budget and concurrency

    static func decisionUsage(kind: DecisionProviderKind, body: Data) -> Int? {
        guard let json = try? ModelWireJSON.decode(body) else { return nil }
        switch kind {
        case .typeSafe: return TypeSafeDecisionAdapter.usage(in: json)?.total
        case .openAIDecisions: return OpenAIDecisionsAdapter.usage(in: json)?.total
        case .geminiDecisions: return GeminiDecisionsAdapter.usage(in: json)?.total
        case .generativeFallback: return nil
        }
    }

    /// Takes a concurrency slot, then — with the slot held, immediately
    /// before the request goes out — runs the whole decision again against
    /// the settings as they are *now*: demo, privacy, master switch, data
    /// class, the route still pointing at the same endpoint with the same
    /// URL and model, then the day's budgets (which already include every
    /// earlier response's tokens). A call can wait in the queue for a long
    /// time; anything the user switched off meanwhile must stop it here.
    /// A test is re-checked for demo, privacy and its endpoint, counted, and
    /// never refused by the budget.
    ///
    /// Returns the API key for this one request, read from the vault only
    /// now — so a key deleted or replaced while the call waited is never
    /// sent. `""` for a keyless loopback endpoint.
    fileprivate func beginRequest(_ ticket: ModelRequestTicket) async throws -> String {
        guard await acquireSlot() else { throw ModelCallError.cancelled }
        if Task.isCancelled {
            releaseSlot()
            throw ModelCallError.cancelled
        }
        if let reason = recheck(ticket) {
            releaseSlot()
            throw ModelGatewayRefusal(reason: reason)
        }
        let budget = environment().settings.budget.clamped
        var state = currentUsage()
        if case .call = ticket.origin {
            if usageUnreadableDay != nil {
                releaseSlot()
                throw ModelGatewayRefusal(reason: .usageStateUnreadable)
            }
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
                throw ModelGatewayRefusal(reason: .budgetExhausted(refusal))
            }
        }
        let key: String
        switch apiKey(for: ticket.credential, baseURL: ticket.baseURL) {
        case let .success(value): key = value
        case let .failure(reason):
            releaseSlot()
            throw ModelGatewayRefusal(reason: reason)
        }
        state.requests += 1
        store(state)
        return key
    }

    /// Charges the response's tokens before the slot is handed on, so the
    /// next queued request is checked against them.
    fileprivate func endRequest(tokens: Int?) {
        charge(tokens: tokens)
        releaseSlot()
    }

    /// The first reason `ticket`'s request may no longer be sent, or `nil`.
    private func recheck(_ ticket: ModelRequestTicket) -> ModelUnavailableReason? {
        let env = environment()
        if isDemoMode() { return .demoMode }
        if env.privacyModeEnabled { return .privacyMode }
        let settings = env.settings
        if case let .call(use, dataClass) = ticket.origin {
            if let reason = gateReason(env: env, use: use, dataClass: dataClass) { return reason }
            switch (use, ticket.target) {
            case let (.generation, .generative(endpoint)):
                if settings.routing.generationEndpointID != endpoint.id { return .notConfigured }
            case let (.decision, .decision(provider, _)):
                if settings.routing.decisionProviderID != provider.id { return .notConfigured }
            default:
                return .notConfigured
            }
        }
        switch ticket.target {
        case let .generative(endpoint):
            guard let current = settings.generativeEndpoint(id: endpoint.id), Self.sameWire(current, endpoint) else {
                return .notConfigured
            }
        case let .decision(provider, fallback):
            guard let current = settings.decisionProvider(id: provider.id), Self.sameWire(current, provider) else {
                return .notConfigured
            }
            if let fallback {
                guard let currentFallback = settings.generativeEndpoint(id: fallback.id),
                      Self.sameWire(currentFallback, fallback)
                else { return .notConfigured }
            }
        }
        return nil
    }

    /// The fields that decide where a request goes and what answers it. A
    /// rename or a key-presence flip does not invalidate a queued call.
    private static func sameWire(_ a: GenerativeEndpointConfig, _ b: GenerativeEndpointConfig) -> Bool {
        a.wireProtocol == b.wireProtocol && a.baseURL == b.baseURL && a.modelID == b.modelID
    }

    private static func sameWire(_ a: DecisionProviderConfig, _ b: DecisionProviderConfig) -> Bool {
        a.kind == b.kind && a.baseURL == b.baseURL && a.modelID == b.modelID && a.fallbackEndpointID == b.fallbackEndpointID
    }

    /// Requests waiting for a slot. For tests that need a call to be queued.
    func queuedRequestCount() -> Int { waiters.count }

    /// Requests holding a slot. For tests.
    func inFlightCount() -> Int { inFlight }

    /// `true` once a slot is held; `false` when the caller was cancelled
    /// while waiting (no slot is held then). Waiting is cancellable: a
    /// cancelled task leaves the queue at once instead of sitting in it
    /// until some other request finishes.
    private func acquireSlot() async -> Bool {
        let limit = environment().settings.budget.clamped.maxConcurrentRequests
        if inFlight < limit, waiters.isEmpty {
            inFlight += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }

    /// Gives the slot back, then admits waiters only while the *current*
    /// limit allows. Lowering the limit with requests in flight therefore
    /// lets the excess drain instead of being handed straight on.
    private func releaseSlot() {
        inFlight = max(0, inFlight - 1)
        admitWaiters()
    }

    private func admitWaiters() {
        let limit = environment().settings.budget.clamped.maxConcurrentRequests
        while inFlight < limit, !waiters.isEmpty {
            inFlight += 1
            waiters.removeFirst().continuation.resume(returning: true)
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
            switch usageStore?.load() {
            case let .loaded(state)?, let .recovered(state)?:
                usage = state
            case .unreadable?:
                // Unknown, not empty: count in memory, refuse budgeted calls
                // today, and leave the file alone (the store has suspended
                // writes).
                usage = ModelUsageState(day: today)
                usageUnreadableDay = today
                SafeLog.warn("model usage state is unreadable; budgeted model calls are paused for today")
            case .missing?, nil:
                usage = ModelUsageState(day: today)
            }
        }
        if let unreadable = usageUnreadableDay, unreadable != today {
            // A new day's counts start at zero whatever the old file said.
            usageUnreadableDay = nil
            usageStore?.resumeWrites()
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
        if let refusal = error as? ModelGatewayRefusal {
            return .unavailable(refusal.reason)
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

/// Thrown when the gateway will not send a request; the gateway turns it
/// into `.unavailable(reason)`, so it never reaches a caller.
struct ModelGatewayRefusal: Error, Equatable {
    let reason: ModelUnavailableReason
}

/// What a metered request belongs to: the call that started it (use and
/// data class, or a connection test), the configuration it was built from,
/// and how to read the token count from its response.
struct ModelRequestTicket: Sendable {
    enum Origin: Sendable {
        case call(ModelUse, ModelDataClass)
        case test
    }

    enum Target: Sendable {
        case generative(GenerativeEndpointConfig)
        /// `fallback` is the generative endpoint a `.generativeFallback`
        /// provider borrows, `nil` for a vendor decision API.
        case decision(DecisionProviderConfig, fallback: GenerativeEndpointConfig?)
    }

    let origin: Origin
    let target: Target
    /// Whose key the request carries, read at send time.
    let credential: ModelCredentialOwner
    /// For the loopback exception (a local server may have no key).
    let baseURL: String
    let authHeader: ModelAuthHeader
    let usage: @Sendable (Data) -> Int?
}

/// How a protocol carries its key. The metered transport adds the header
/// after it reads the key, so no request is built with a key in advance.
struct ModelAuthHeader: Sendable, Equatable {
    let name: String
    let prefix: String

    init(name: String, prefix: String = "") {
        self.name = name
        self.prefix = prefix
    }

    init(for wire: ModelWireProtocol) {
        switch wire {
        case .openAIChat: self.init(name: "Authorization", prefix: "Bearer ")
        case .anthropicMessages: self.init(name: "x-api-key")
        case .geminiGenerateContent: self.init(name: "x-goog-api-key")
        }
    }

    init(for kind: DecisionProviderKind) {
        switch kind {
        case .typeSafe, .openAIDecisions, .generativeFallback: self.init(name: "Authorization", prefix: "Bearer ")
        case .geminiDecisions: self.init(name: "x-goog-api-key")
        }
    }
}

/// Wraps the real transport so every HTTP request — including each of the
/// generative fallback's per-question requests — takes a concurrency slot,
/// passes the gateway's full check again, and is charged against the day's
/// budget before it is sent; its tokens are charged as soon as it returns.
struct MeteredTransport: ModelHTTPTransport {
    let gateway: ModelGateway
    let base: ModelHTTPTransport
    let ticket: ModelRequestTicket

    func send(_ request: ModelHTTPRequest, timeout: TimeInterval, maxResponseBytes: Int) async throws -> ModelHTTPResponse {
        let key = try await gateway.beginRequest(ticket)
        var request = request
        if !key.isEmpty {
            request.headers[ticket.authHeader.name] = ticket.authHeader.prefix + key
        }
        do {
            let response = try await base.send(request, timeout: timeout, maxResponseBytes: maxResponseBytes)
            let tokens = (200..<300).contains(response.status) ? ticket.usage(response.body) : nil
            await gateway.endRequest(tokens: tokens)
            return response
        } catch {
            await gateway.endRequest(tokens: nil)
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
