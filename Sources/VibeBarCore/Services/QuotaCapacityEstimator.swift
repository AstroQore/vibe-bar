import Foundation

/// Which local usage draws on one quota pool.
///
/// The quota axis (a bucket of a `ToolType`) and the usage axis (ledger rows
/// by tool, `Harness` and model) are kept apart on purpose (`AGENTS.md`
/// § 7.1). This table is the one place they are joined, and only where the
/// join is known: a pool whose consumers the code cannot name has no row and
/// therefore no estimate.
public struct QuotaCapacityAttribution: Sendable, Equatable {
    /// The ledger's `tool` column for these rows (`Harness.quotaTool`).
    public let ledgerTool: ToolType
    /// Harnesses whose rows draw on the pool.
    public let harnesses: [Harness]
    /// Lower-case substrings of the model name that draw on the pool; nil
    /// means every model.
    public let modelSubstrings: [String]?

    public init(ledgerTool: ToolType, harnesses: [Harness], modelSubstrings: [String]? = nil) {
        self.ledgerTool = ledgerTool
        self.harnesses = harnesses
        self.modelSubstrings = modelSubstrings
    }
}

public enum QuotaCapacityAttributionTable {
    public struct Entry: Sendable, Equatable {
        public let tool: ToolType
        public let bucketId: String
        public let attribution: QuotaCapacityAttribution
    }

    private static let codex = QuotaCapacityAttribution(ledgerTool: .codex, harnesses: [.codex, .chatgptWork])
    private static let claude = QuotaCapacityAttribution(ledgerTool: .claude, harnesses: [.claudeCode, .claudeCowork])

    private static func claudeModel(_ family: String) -> QuotaCapacityAttribution {
        QuotaCapacityAttribution(ledgerTool: .claude, harnesses: [.claudeCode, .claudeCowork], modelSubstrings: [family])
    }

    private static func antigravity(_ families: [String]) -> QuotaCapacityAttribution {
        QuotaCapacityAttribution(ledgerTool: .antigravity, harnesses: [.antigravity], modelSubstrings: families)
    }

    /// Every attributed pool. `Harness.quotaTool` already says Codex and
    /// ChatGPT Work share the Codex pool and Claude Code and Claude Cowork
    /// the Claude one; the model-scoped rows narrow those by model name.
    public static let entries: [Entry] = [
        Entry(tool: .codex, bucketId: "five_hour", attribution: codex),
        Entry(tool: .codex, bucketId: "weekly", attribution: codex),
        Entry(tool: .claude, bucketId: "five_hour", attribution: claude),
        Entry(tool: .claude, bucketId: "weekly", attribution: claude),
        Entry(tool: .claude, bucketId: "weekly_opus", attribution: claudeModel("opus")),
        Entry(tool: .claude, bucketId: "weekly_sonnet", attribution: claudeModel("sonnet")),
        Entry(tool: .claude, bucketId: "weekly_fable", attribution: claudeModel("fable")),
        Entry(tool: .antigravity, bucketId: "gemini_five_hour", attribution: antigravity(["gemini"])),
        Entry(tool: .antigravity, bucketId: "gemini_weekly", attribution: antigravity(["gemini"])),
        Entry(tool: .antigravity, bucketId: "claude_gpt_five_hour", attribution: antigravity(["claude", "gpt"])),
        Entry(tool: .antigravity, bucketId: "claude_gpt_weekly", attribution: antigravity(["claude", "gpt"])),
    ]

    public static func attribution(tool: ToolType, bucketId: String) -> QuotaCapacityAttribution? {
        entries.first { $0.tool == tool && $0.bucketId == bucketId }?.attribution
    }
}

/// What the ledger holds for one window, plus what it says about its own
/// coverage. Produced by `UsageEventLedger.quotaWindowUsage`.
public struct QuotaWindowLedgerUsage: Sendable, Equatable {
    public var requests: Int
    public var unpricedRequests: Int
    public var tokens: Int64
    public var costMicros: Int64
    /// Earliest usage the ledger has for the attributed tool and harnesses
    /// (request rows or daily rollups), nil when it has none at all.
    public var earliestUsageAt: Date?
    /// The oldest local day that still has request-level rows for the tool,
    /// as `yyyy-MM-dd`; nil when nothing was ever rolled up.
    public var detailFloorDay: String?
    /// The window start as the ledger's own local day string.
    public var windowStartDay: String

    public init(
        requests: Int,
        unpricedRequests: Int,
        tokens: Int64,
        costMicros: Int64,
        earliestUsageAt: Date?,
        detailFloorDay: String?,
        windowStartDay: String
    ) {
        self.requests = requests
        self.unpricedRequests = unpricedRequests
        self.tokens = tokens
        self.costMicros = costMicros
        self.earliestUsageAt = earliestUsageAt
        self.detailFloorDay = detailFloorDay
        self.windowStartDay = windowStartDay
    }
}

/// An estimate of what a whole quota window holds, from this Mac's ledger.
public struct QuotaCapacityEstimate: Sendable, Equatable {
    public enum UnreliableReason: String, Sendable, Equatable, CaseIterable {
        /// Under `minimumUsedPercent` used: the ratio would be mostly noise.
        case lowUsage
        /// At or past 100%: later calls may have been paid from credits or
        /// extra usage, which the ledger cannot tell from the pool.
        case limitReached
        /// No reset time or no window length, so no window start.
        case windowStartUnknown
        /// The window has not started.
        case notStarted
        /// No attribution row: the code cannot say which local usage draws
        /// on this pool.
        case attributionUnknown
        /// The ledger does not reach back to the window start (it began
        /// later, the tool was never scanned, or the start falls in days
        /// already folded into daily rollups).
        case ledgerCoverage
        /// Nothing attributed was used in the window on this Mac.
        case noAttributedUsage
        /// Another account of the same provider had a window overlapping this
        /// one and was read during it. The ledger has no account dimension,
        /// so this Mac's usage cannot be split between them, and counting
        /// all of it against each would overstate every window.
        case multipleAccounts
        /// Privacy mode clears derived spend data.
        case privacyMode
        /// The ledger is not open or the query failed.
        case ledgerUnavailable
    }

    /// Every estimate counts this Mac's ledger only. Other machines, the
    /// provider's web and desktop apps and cloud tasks draw on the same pool
    /// unseen, so the figure is a lower bound of the window's real size.
    public static let basis = "localLedgerLowerBound"

    public var tokens: Int64?
    /// At API list prices; nil when any attributed request was unpriced.
    public var costUSD: Double?
    public var usedPercent: Double
    public var windowStart: Date?
    public var unreliableReason: UnreliableReason?

    public var isReliable: Bool { unreliableReason == nil }

    public static func unreliable(_ reason: UnreliableReason, usedPercent: Double, windowStart: Date? = nil) -> Self {
        QuotaCapacityEstimate(tokens: nil, costUSD: nil, usedPercent: usedPercent,
                              windowStart: windowStart, unreliableReason: reason)
    }
}

/// Estimates a whole window's size: what the ledger attributes to the pool
/// since the window began, divided by the share of the window used.
///
/// Pure. The ledger query (`UsageEventLedger.quotaWindowUsage`) is the only
/// I/O, and it is the caller's to run off the main actor; `preflight` says
/// whether the query is worth running at all.
public enum QuotaCapacityEstimator {
    public static let minimumUsedPercent = 5.0
    /// A first local request within this of the window start still counts as
    /// covering it: a window that starts on first use starts at that request.
    public static let coverageSlackSeconds: TimeInterval = 120

    /// The window start: reset minus the window length.
    public static func windowStart(for bucket: QuotaBucket) -> Date? {
        guard let resetAt = bucket.resetAt, let seconds = bucket.rawWindowSeconds, seconds > 0 else { return nil }
        return resetAt.addingTimeInterval(-TimeInterval(seconds))
    }

    /// Either the query to run, or the answer that makes running it pointless.
    public enum Preflight: Sendable, Equatable {
        case query(QuotaCapacityAttribution, windowStart: Date)
        case settled(QuotaCapacityEstimate)
    }

    /// Whether an account other than `accountId`, of the same quota tool, had
    /// a running window overlapping `[windowStart, windowEnd)` and a reading
    /// taken inside it — i.e. was in use alongside this one. An account with
    /// no running window (none reported, or only windows not started) or
    /// read only outside this window does not count.
    public static func hasOverlappingAccount(
        accountId: String,
        tool: ToolType,
        windowStart: Date,
        windowEnd: Date,
        accounts: [AccountQuota]
    ) -> Bool {
        accounts.contains { other in
            guard other.accountId != accountId, other.tool == tool,
                  other.queriedAt >= windowStart, other.queriedAt <= windowEnd
            else { return false }
            return other.buckets.contains { bucket in
                guard !bucket.notStarted, let start = Self.windowStart(for: bucket), let end = bucket.resetAt
                else { return false }
                return start < windowEnd && end > windowStart
            }
        }
    }

    public static func preflight(
        tool: ToolType,
        bucket: QuotaBucket,
        privacyMode: Bool,
        sharedWithOtherAccount: Bool = false
    ) -> Preflight {
        let used = bucket.usedPercent
        if privacyMode { return .settled(.unreliable(.privacyMode, usedPercent: used)) }
        guard let attribution = QuotaCapacityAttributionTable.attribution(tool: tool, bucketId: bucket.id) else {
            return .settled(.unreliable(.attributionUnknown, usedPercent: used))
        }
        if bucket.notStarted { return .settled(.unreliable(.notStarted, usedPercent: used)) }
        guard bucket.hasPercentage, !bucket.hasRollingReset, let start = windowStart(for: bucket) else {
            return .settled(.unreliable(.windowStartUnknown, usedPercent: used))
        }
        if used < minimumUsedPercent { return .settled(.unreliable(.lowUsage, usedPercent: used, windowStart: start)) }
        if used >= 100 { return .settled(.unreliable(.limitReached, usedPercent: used, windowStart: start)) }
        if sharedWithOtherAccount {
            return .settled(.unreliable(.multipleAccounts, usedPercent: used, windowStart: start))
        }
        return .query(attribution, windowStart: start)
    }

    /// The estimate from a bucket and what the ledger holds for its window.
    public static func estimate(
        tool: ToolType,
        bucket: QuotaBucket,
        usage: QuotaWindowLedgerUsage?,
        privacyMode: Bool,
        sharedWithOtherAccount: Bool = false
    ) -> QuotaCapacityEstimate {
        let start: Date
        switch preflight(tool: tool, bucket: bucket, privacyMode: privacyMode,
                         sharedWithOtherAccount: sharedWithOtherAccount) {
        case .settled(let estimate): return estimate
        case .query(_, let windowStart): start = windowStart
        }
        let used = bucket.usedPercent
        guard let usage else { return .unreliable(.ledgerUnavailable, usedPercent: used, windowStart: start) }
        guard let earliest = usage.earliestUsageAt,
              earliest <= start.addingTimeInterval(coverageSlackSeconds)
        else { return .unreliable(.ledgerCoverage, usedPercent: used, windowStart: start) }
        // Request rows on and after the floor day only; a window starting on
        // a folded day cannot be split out of that day's total.
        if let floor = usage.detailFloorDay, floor >= usage.windowStartDay {
            return .unreliable(.ledgerCoverage, usedPercent: used, windowStart: start)
        }
        guard usage.requests > 0, usage.tokens > 0 else {
            return .unreliable(.noAttributedUsage, usedPercent: used, windowStart: start)
        }
        let scale = 100 / used
        let tokens = Int64((Double(usage.tokens) * scale).rounded())
        let cost: Double? = usage.unpricedRequests == 0
            ? Double(usage.costMicros) / 1_000_000 * scale
            : nil
        return QuotaCapacityEstimate(tokens: tokens, costUSD: cost, usedPercent: used,
                                     windowStart: start, unreliableReason: nil)
    }
}
