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

/// Reads and writes `session_insights.json`.
///
/// The file holds decisions that cannot be rebuilt from any session log —
/// accepted and ignored project suggestions, which turns were already
/// announced, today's counts — so it goes through `LastGoodStateFile`: the
/// previous good generation is kept as `.bak`, a damaged file is copied
/// aside as `.bad-<UTC>`, and a file that is there but unreadable (with no
/// usable `.bak`) is *unknown*: the store starts empty in memory and never
/// writes over it for the rest of the process.
///
/// Writes are coalesced: a burst of changes costs one write after
/// `flushDelay`, and nothing is written when nothing changed. `flush()` is
/// synchronous, so the app's termination path can call it. `url == nil`
/// keeps everything in memory (tests).
public final class SessionInsightStore: @unchecked Sendable {
    /// Thousands of category verdicts are a few hundred KB; far larger is
    /// corrupt.
    static let maxBytes = 16 * 1024 * 1024

    private let url: URL?
    private let base: URL?
    private let flushDelay: TimeInterval
    private let lock = NSLock()
    private var file: LastGoodStateFile?
    private var state = SessionInsightState()
    private var loaded = false
    private var dirty = false
    private var flushScheduled = false
    private var writesSuspended = false
    /// Writes that reached the disk; tests use it.
    public private(set) var writeCount = 0

    public init(url: URL? = VibeBarLocalStore.sessionInsightsURL, base: URL? = nil, flushDelay: TimeInterval = 2) {
        self.url = url
        self.base = base ?? url?.deletingLastPathComponent()
        self.flushDelay = flushDelay
        self.file = url.map { LastGoodStateFile(url: $0, maxBytes: Self.maxBytes) }
    }

    public func snapshot() -> SessionInsightState {
        lock.withLock {
            loadIfNeeded()
            return state
        }
    }

    /// `true` while the file on disk is unknown and must not be replaced.
    public var isWriteSuspended: Bool {
        lock.withLock {
            loadIfNeeded()
            return writesSuspended
        }
    }

    /// Applies `change` and schedules a write when it moved anything.
    /// Returns what `change` returned.
    @discardableResult
    public func update<T>(_ change: (inout SessionInsightState) -> T) -> T {
        let (result, schedule) = lock.withLock { () -> (T, Bool) in
            loadIfNeeded()
            var next = state
            let result = change(&next)
            if next.workCategories.count > SessionInsightState.maxCategoryEntries {
                let keep = next.workCategories
                    .sorted { $0.value.decidedAt > $1.value.decidedAt }
                    .prefix(SessionInsightState.maxCategoryEntries)
                next.workCategories = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
            }
            guard next != state else { return (result, false) }
            state = next
            dirty = true
            guard url != nil, !flushScheduled else { return (result, false) }
            flushScheduled = true
            return (result, true)
        }
        if schedule {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + flushDelay) { [weak self] in
                self?.flush()
            }
        }
        return result
    }

    /// Records the user's answer to a project suggestion and writes it at
    /// once: a choice the user just made must survive an immediate quit.
    public func recordAttribution(_ decision: ProjectAttributionDecision, for key: String) {
        update { $0.attributions[key] = decision }
        flush()
    }

    /// Writes now if anything is pending. Synchronous and cheap when clean.
    public func flush() {
        lock.withLock {
            flushScheduled = false
            guard dirty, !writesSuspended, let base, var file else { return }
            do {
                let data = try Self.encoder.encode(state)
                try VibeBarLocalStore.ensureDirectory(base)
                try file.write(data) { (try? Self.decoder.decode(SessionInsightState.self, from: $0)) != nil }
                self.file = file
                dirty = false
                writeCount += 1
            } catch {
                self.file = file
                SafeLog.warn("Writing session insights failed: \(SafeLog.sanitize(String(describing: type(of: error))))")
            }
        }
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard var file else { return }
        let read = file.read { try Self.decoder.decode(SessionInsightState.self, from: $0) }
        self.file = file
        switch read {
        case let .loaded(value), let .recovered(value):
            state = value
        case .missing:
            break
        case .unreadable:
            // Unknown, not empty: decisions in it cannot be rebuilt, so it
            // stays exactly as it is.
            writesSuspended = true
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
