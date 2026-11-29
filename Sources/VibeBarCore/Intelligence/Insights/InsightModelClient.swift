import Foundation

/// The part of `ModelGateway` the applications use. A protocol so tests can
/// count calls without a transport; the app passes the gateway itself.
public protocol InsightDecisionGateway: Sendable {
    func decide(_ request: DecisionRequest, purpose: ModelCallPurpose) async -> ModelResult<DecisionResponse>
    func availability(for use: ModelUse, dataClass: ModelDataClass) async -> ModelUnavailableReason?
}

extension ModelGateway: InsightDecisionGateway {}

/// Why an application did not get a model answer. Every case is a normal
/// state the application handles by keeping its rule result.
public enum InsightSkipReason: Equatable, Sendable {
    /// The application's own switch is off.
    case featureOff
    /// No gateway was given (a build or test without the model layer).
    case noGateway
    /// This purpose's daily cap is spent.
    case dailyCapReached
    /// A recent failure; the purpose waits before trying again.
    case coolingDown(until: Date)
    /// The gateway refused before sending (off, not permitted, budget…).
    case unavailable(ModelUnavailableReason)
    /// The request was sent and failed (category only).
    case failed(String)
}

public enum InsightCallOutcome: Sendable {
    case answered(DecisionResponse)
    case skipped(InsightSkipReason)

    public var response: DecisionResponse? {
        if case let .answered(response) = self { return response }
        return nil
    }
}

/// The one way an application asks the decision model.
///
/// In order, before anything reaches the gateway: the application's switch,
/// this purpose's daily cap (`ModelInsightSettings.dailyRequestLimitPerPurpose`,
/// counted in `session_insights.json`), and a cool-down after a failure — so
/// a broken endpoint costs one request per `cooldown`, not a retry storm.
/// Then the gateway's own availability check (master switch, route, data
/// class, privacy and demo mode), which sends nothing. Only then is the
/// request sent, through `ModelGateway.decide`, which checks all of that
/// again and enforces the global budgets.
///
/// Nothing here retries. A skipped or failed call is the caller's cue to
/// keep its rule result.
public actor InsightModelClient {
    public typealias SettingsProvider = @Sendable () -> ModelInsightSettings

    /// How long a purpose waits after a failed request.
    public static let defaultCooldown: TimeInterval = 10 * 60

    private let gateway: InsightDecisionGateway?
    private let settings: SettingsProvider
    private let store: SessionInsightStore
    private let now: @Sendable () -> Date
    private let timeZone: TimeZone
    private let cooldown: TimeInterval
    /// Rewritten to `~` in every request (`InsightText.redactingHomePaths`).
    private let home: String
    private var cooldownUntil: [InsightPurpose: Date] = [:]

    public init(
        gateway: InsightDecisionGateway?,
        settings: @escaping SettingsProvider,
        store: SessionInsightStore,
        now: @escaping @Sendable () -> Date = { Date() },
        timeZone: TimeZone = .current,
        cooldown: TimeInterval = InsightModelClient.defaultCooldown,
        home: String = RealHomeDirectory.path
    ) {
        self.home = home
        self.gateway = gateway
        self.settings = settings
        self.store = store
        self.now = now
        self.timeZone = timeZone
        self.cooldown = cooldown
    }

    /// The first reason a call for `purpose` would be skipped, or `nil` when
    /// it would be attempted. Sends nothing and counts nothing.
    public func skipReason(for purpose: InsightPurpose) async -> InsightSkipReason? {
        let current = settings()
        guard current.isEnabled(purpose) else { return .featureOff }
        guard let gateway else { return .noGateway }
        let date = now()
        if let until = cooldownUntil[purpose], until > date { return .coolingDown(until: until) }
        let day = ModelUsageState.dayKey(for: date, timeZone: timeZone)
        let state = store.snapshot()
        let used = state.budgetDay == day ? state.budgetCounts[purpose.rawValue] ?? 0 : 0
        if used >= current.dailyRequestLimitPerPurpose { return .dailyCapReached }
        if let reason = await gateway.availability(for: .decision, dataClass: purpose.dataClass) {
            return .unavailable(reason)
        }
        return nil
    }

    public func decide(_ request: DecisionRequest, purpose: InsightPurpose) async -> InsightCallOutcome {
        if let reason = await skipReason(for: purpose) { return .skipped(reason) }
        guard let gateway else { return .skipped(.noGateway) }
        let limit = settings().dailyRequestLimitPerPurpose
        let day = ModelUsageState.dayKey(for: now(), timeZone: timeZone)
        // Reserve before sending, so concurrent callers cannot overrun the cap.
        let reserved = store.update { state -> Bool in
            if state.budgetDay != day {
                state.budgetDay = day
                state.budgetCounts = [:]
            }
            let used = state.budgetCounts[purpose.rawValue] ?? 0
            guard used < limit else { return false }
            state.budgetCounts[purpose.rawValue] = used + 1
            return true
        }
        guard reserved else { return .skipped(.dailyCapReached) }
        // Whatever a caller built, no home path leaves the Mac.
        let outgoing = InsightText.redactingHomePaths(request, home: home)
        let result = await gateway.decide(outgoing, purpose: purpose.callPurpose)
        switch result {
        case let .success(response):
            return .answered(response)
        case let .unavailable(reason):
            // Nothing was sent: give the reservation back.
            store.update { state in
                guard state.budgetDay == day, let used = state.budgetCounts[purpose.rawValue], used > 0 else { return }
                state.budgetCounts[purpose.rawValue] = used - 1
            }
            if case .budgetExhausted = reason { startCooldown(purpose, seconds: nil) }
            return .skipped(.unavailable(reason))
        case let .failed(error):
            if case let .rateLimited(retryAfter) = error {
                startCooldown(purpose, seconds: retryAfter)
            } else if error != .cancelled {
                startCooldown(purpose, seconds: nil)
            }
            return .skipped(.failed(error.category))
        }
    }

    /// Today's request count per purpose, for Settings.
    public func todayCounts() async -> [InsightPurpose: Int] {
        let day = ModelUsageState.dayKey(for: now(), timeZone: timeZone)
        let state = store.snapshot()
        guard state.budgetDay == day else { return [:] }
        var out: [InsightPurpose: Int] = [:]
        for purpose in InsightPurpose.allCases {
            if let count = state.budgetCounts[purpose.rawValue], count > 0 { out[purpose] = count }
        }
        return out
    }

    private func startCooldown(_ purpose: InsightPurpose, seconds: TimeInterval?) {
        let wait = max(cooldown, seconds ?? 0)
        cooldownUntil[purpose] = now().addingTimeInterval(wait)
    }
}

extension DecisionResponse {
    /// The chosen option and its probability for a Choice question, when
    /// the provider answered it.
    public func choice(_ id: String) -> (option: String, probability: Double)? {
        guard let answer = answers[id]?.choiceAnswer else { return nil }
        let probability = answer.probabilities[answer.choice] ?? answer.probabilities.values.max() ?? 0
        return (answer.choice, probability)
    }

    /// The yes probability of a Noul question.
    public func noul(_ id: String) -> Double? {
        answers[id]?.noulAnswer?.yes
    }
}
