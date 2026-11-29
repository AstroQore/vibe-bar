import Foundation

extension VibeBarLocalStore {
    /// `~/.vibebar/session_insights.json` (`SessionInsightStore`).
    public static var sessionInsightsURL: URL {
        sessionInsightsURL(homeDirectory: RealHomeDirectory.path)
    }

    public static func sessionInsightsURL(homeDirectory: String) -> URL {
        baseDirectory(homeDirectory: homeDirectory).appendingPathComponent("session_insights.json")
    }
}

/// What the model applications remember between launches. Keys, verdicts
/// and counts only: no prompt, excerpt or model output is ever part of it.
public struct SessionInsightState: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    /// The work-category cache keeps at most this many sessions, newest first.
    public static let maxCategoryEntries = 5_000

    public var version: Int
    /// Requests per purpose on `budgetDay` (`InsightPurpose.rawValue` keys).
    public var budgetDay: String
    public var budgetCounts: [String: Int]
    /// Work categories by `SessionInsightKey`.
    public var workCategories: [String: SessionWorkCategoryVerdict]
    /// The user's answers to project suggestions, by `SessionInsightKey`.
    public var attributions: [String: ProjectAttributionDecision]
    /// Which turn of which session was already announced.
    public var notifications: SessionTurnNotificationGate

    public init(
        budgetDay: String = "",
        budgetCounts: [String: Int] = [:],
        workCategories: [String: SessionWorkCategoryVerdict] = [:],
        attributions: [String: ProjectAttributionDecision] = [:],
        notifications: SessionTurnNotificationGate = SessionTurnNotificationGate()
    ) {
        self.version = Self.currentVersion
        self.budgetDay = budgetDay
        self.budgetCounts = budgetCounts
        self.workCategories = workCategories
        self.attributions = attributions
        self.notifications = notifications
    }

    private enum CodingKeys: String, CodingKey {
        case version, budgetDay, budgetCounts, workCategories, attributions, notifications
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            budgetDay: c.lenient(String.self, .budgetDay, ""),
            budgetCounts: c.lenient([String: Int].self, .budgetCounts, [:]),
            workCategories: c.lenient([String: SessionWorkCategoryVerdict].self, .workCategories, [:]),
            attributions: c.lenient([String: ProjectAttributionDecision].self, .attributions, [:]),
            notifications: c.lenient(SessionTurnNotificationGate.self, .notifications, SessionTurnNotificationGate())
        )
    }
}

/// The stable key a session is remembered under: provider and session id,
/// never its path.
public enum SessionInsightKey {
    public static func of(_ summary: SessionSummary) -> String {
        "\(summary.provider.rawValue):\(summary.sessionID)"
    }
}

/// Reads and writes `session_insights.json`. Writes are coalesced: a burst
/// of changes (a batch of categories, a budget tick) costs one write, and
/// nothing is written when nothing changed. `url == nil` keeps everything in
/// memory (tests).
public actor SessionInsightStore {
    private let url: URL?
    private let base: URL?
    private let flushDelay: Duration
    private var state: SessionInsightState
    private var loaded = false
    private var dirty = false
    private var flushTask: Task<Void, Never>?

    public init(url: URL? = VibeBarLocalStore.sessionInsightsURL, base: URL? = nil, flushDelay: Duration = .seconds(2)) {
        self.url = url
        self.base = base ?? url?.deletingLastPathComponent()
        self.flushDelay = flushDelay
        self.state = SessionInsightState()
    }

    public func snapshot() -> SessionInsightState {
        loadIfNeeded()
        return state
    }

    /// Applies `change` and schedules a write when it moved anything.
    /// Returns what `change` returned.
    @discardableResult
    public func update<T: Sendable>(_ change: @Sendable (inout SessionInsightState) -> T) -> T {
        loadIfNeeded()
        var next = state
        let result = change(&next)
        if next.workCategories.count > SessionInsightState.maxCategoryEntries {
            let keep = next.workCategories
                .sorted { $0.value.decidedAt > $1.value.decidedAt }
                .prefix(SessionInsightState.maxCategoryEntries)
            next.workCategories = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        guard next != state else { return result }
        state = next
        dirty = true
        scheduleFlush()
        return result
    }

    /// Writes now if anything is pending.
    public func flush() {
        flushTask?.cancel()
        flushTask = nil
        guard dirty, let url, let base else {
            dirty = false
            return
        }
        do {
            try VibeBarLocalStore.writeCompactJSON(state, to: url, base: base)
            dirty = false
        } catch {
            SafeLog.warn("Writing session insights failed: \(SafeLog.sanitize(error.localizedDescription))")
        }
    }

    private func scheduleFlush() {
        guard flushTask == nil, url != nil else { return }
        let delay = flushDelay
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            state = try VibeBarLocalStore.readJSON(SessionInsightState.self, from: url)
        } catch {
            // Derived data: an unreadable file is rebuilt, not trusted.
            SafeLog.warn("Session insights unreadable; starting over: \(SafeLog.sanitize(error.localizedDescription))")
            state = SessionInsightState()
        }
    }
}
