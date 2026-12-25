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
    public var syncedRequests: Int = 0
    public var includesUnverifiedWriterUsage = false
    public var contributingDevices: Set<String> = []
    /// A cached sum at a fixed ledger revision stays valid up to this instant.
    public var nextEventAt: Date = .distantFuture
    public var unpricedRequests: Int
    public var tokens: Int64
    public var costMicros: Int64
    /// Earliest local evidence for the tool and harnesses, or earlier
    /// request evidence from a contributing peer.
    public var earliestUsageAt: Date?
    /// The local scan is ready and each contributing peer reaches the counting start.
    var syncedCoverageIsComplete = false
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
        /// The allowance refilled inside the window (a reset credit, an early
        /// provider reset) and when exactly is not known, or the observations
        /// have a gap long enough to hide one. Counting from the window start
        /// would add the previous fill's tokens to this one's share.
        case refilledMidWindow
        /// Privacy mode clears derived spend data.
        case privacyMode
        /// The ledger is not open or the query failed.
        case ledgerUnavailable
    }

    /// Usage may be incomplete or duplicated and the share is rounded.
    public static let basis = "device"
    public var usageBasis: String {
        includesSyncedUsage ? "synced" : Self.basis
    }

    public var tokens: Int64?
    /// At API list prices; nil when any attributed request was unpriced.
    public var costUSD: Double?
    public var usedPercent: Double
    public var windowStart: Date?
    public var unreliableReason: UnreliableReason?
    public var includesSyncedUsage: Bool = false
    public var includesUnverifiedWriterUsage: Bool = false
    public var readingAt: Date?

    public func matchesWindow(_ bucket: QuotaBucket) -> Bool {
        switch (windowStart, QuotaCapacityEstimator.windowStart(for: bucket)) {
        case let (a?, b?): return abs(a.timeIntervalSince(b)) <= 1
        case (nil, nil): return true
        default: return false
        }
    }


    public func matchesReading(_ bucket: QuotaBucket, at time: Date) -> Bool {
        matchesWindow(bucket) && readingAt == time && usedPercent == bucket.usedPercent
    }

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
    /// A first request this close to the counting start still counts as
    /// covering it: a window that starts on first use starts at that request.
    public static let coverageSlackSeconds: TimeInterval = 120

    /// The window start: reset minus the window length.
    public static func windowStart(for bucket: QuotaBucket) -> Date? {
        guard let resetAt = bucket.resetAt, let seconds = bucket.rawWindowSeconds, seconds > 0 else { return nil }
        return resetAt.addingTimeInterval(-TimeInterval(seconds))
    }

    /// Where the ledger query for a window estimate stops: at the quota
    /// reading the used share came from, never past it. Usage the ledger
    /// ingested after that reading is not part of the share it is divided
    /// by — a retained older reading would otherwise grow with every newer
    /// request. Never before `countingFrom`.
    public static func usageQueryEnd(bucket: QuotaBucket, readingAt: Date, countingFrom: Date) -> Date {
        max(countingFrom, min(bucket.resetAt ?? readingAt, readingAt))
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
        accounts: [AccountQuota],
        observations: [FillTimelinePoint] = []
    ) -> Bool {
        if hasOtherAccountReading(accountId: accountId, tool: tool, from: windowStart, to: windowEnd,
                                  observations: observations, requireOverlap: true) { return true }
        return accounts.contains { other in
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

    public static func hasOtherAccountReading(accountId: String, tool: ToolType, from: Date, to: Date,
                                              observations: [FillTimelinePoint], requireOverlap: Bool = false) -> Bool {
        observations.contains { point in
            guard point.accountId != accountId, point.tool == tool, point.sampledAt >= from, point.sampledAt < to
            else { return false }
            guard requireOverlap else { return true }
            guard let reset = point.resetAt, let seconds = point.rawWindowSeconds, seconds > 0 else { return false }
            return reset > from && reset.addingTimeInterval(-TimeInterval(seconds)) < to
        }
    }

    /// Where counting starts once refills inside the window are accounted for.
    public enum CountingStart: Sendable, Equatable {
        /// Count from this moment: the window start, or the first read that
        /// saw the latest mid-window refill.
        case from(Date, baselineUsedPercent: Double = 0)
        /// A refill happened (or cannot be ruled out) and its time is not
        /// known closely enough.
        case refillTimeUnknown
    }

    /// A drop of at least this many points between two reads is a refill:
    /// within one cycle used percent only grows, and one point absorbs
    /// rounding.
    public static let refillDropPoints = 2.0
    /// A refill whose time is bracketed this tightly counts as known.
    public static let refillTimeTolerance: TimeInterval = 30 * 60
    /// Reads further apart than this could hide a refill and the climb after
    /// it, so the window is not trusted past such a gap.
    public static let maximumObservationGap: TimeInterval = 12 * 60 * 60
    /// A prior deadline this close to the nominal start may be the reset
    /// that opened this window if the observations also show a clock advance.
    public static let boundaryTolerance: TimeInterval = 5 * 60

    /// Decide where to start counting, from what was already recorded — no
    /// new collection:
    ///
    /// - `observations`: the bucket's used-percent reads
    ///   (`QuotaService.observationsByAccountBucket`); a fall of
    ///   `refillDropPoints` between two reads is a refill in between. Antigravity
    ///   uses a stronger usage-only signal shared with subscription history.
    /// - `cycles`: the bucket's inferred cycles (`SubscriptionHistoryStore`);
    ///   one that completed inside the window is a refill, bracketed by its
    ///   `resetDetails`, or exact when a credit receipt is attached.
    /// - `redemptions`: the account's reset-credit events; a receipt is an
    ///   exact time, an inferred one is bracketed by `observedAfter`.
    ///
    /// The latest refill inside the window wins. When its time is bracketed
    /// within `refillTimeTolerance`, counting starts at the bracket's end (the
    /// first read after it) — usage between the refill and that read is left
    /// out of the approximation. A wider bracket, or reads
    /// further apart than `maximumObservationGap` after the counting start,
    /// is `.refillTimeUnknown`.
    public static func countingStart(
        accountId: String,
        bucketId: String,
        windowStart: Date,
        now: Date,
        observations: [FillTimelinePoint],
        cycles: [SubscriptionWindowSample],
        redemptions: [ResetCreditEvent]
    ) -> CountingStart {
        struct Refill {
            let lower: Date?
            let upper: Date
            let baseline: Double?
        }
        var refills: [Refill] = []

        func opensWindow(previousReset: Date?, nextReset: Date?, after: Date, before: Date) -> Bool {
            guard let previousReset, let nextReset,
                  abs(previousReset.timeIntervalSince(windowStart)) <= boundaryTolerance,
                  nextReset.timeIntervalSince(windowStart) > boundaryTolerance
            else { return false }
            return after <= previousReset.addingTimeInterval(boundaryTolerance)
                && before >= previousReset.addingTimeInterval(-boundaryTolerance)
        }

        let points = observations
            .filter { $0.accountId == accountId && $0.bucketId == bucketId && $0.sampledAt <= now }
            .sorted { $0.sampledAt < $1.sampledAt }
        for (previous, next) in zip(points, points.dropFirst()) {
            let isRefill = next.tool == .antigravity
                ? AntigravityRefillEvidence.isDecisiveDrop(previous: previous.usedPercent, current: next.usedPercent)
                : previous.usedPercent - next.usedPercent >= refillDropPoints
            guard isRefill, !opensWindow(previousReset: previous.resetAt, nextReset: next.resetAt,
                               after: previous.sampledAt, before: next.sampledAt) else { continue }
            refills.append(Refill(lower: previous.sampledAt, upper: next.sampledAt, baseline: next.usedPercent))
        }
        for cycle in cycles where cycle.accountId == accountId && cycle.bucketId == bucketId {
            guard let completedAt = cycle.completedAt,
                  !AntigravityRefillEvidence.isUncorroboratedStoredRefill(cycle)
            else { continue }
            if let credit = cycle.creditRedemptionDate, !cycle.creditRedemptionInferred {
                refills.append(Refill(lower: credit, upper: credit, baseline: 0))
            } else if let details = cycle.resetDetails {
                guard !opensWindow(previousReset: details.previousResetAt, nextReset: details.nextResetAt,
                                   after: details.observedAfter, before: details.observedBefore) else { continue }
                refills.append(Refill(lower: details.observedAfter, upper: details.observedBefore, baseline: details.nextUsedPercent))
            } else {
                // The cycle's last read before it closed brackets the refill.
                refills.append(Refill(lower: cycle.lastSeenAt < completedAt ? cycle.lastSeenAt : nil, upper: completedAt, baseline: nil))
            }
        }
        for credit in redemptions where credit.clears?.contains(bucketId) ?? true {
            refills.append(credit.isInferred
                ? Refill(lower: credit.observedAfter, upper: credit.occurredAt, baseline: nil)
                : Refill(lower: credit.occurredAt, upper: credit.occurredAt, baseline: 0))
        }

        let inside = refills.filter { refill in
            guard refill.upper <= now, refill.upper > windowStart else { return false }
            return (refill.lower ?? refill.upper) >= windowStart
        }
        // A narrower observation or a receipt contained in a broad drop
        // describes the same transition. Keep disjoint later drops.
        let narrowed = inside.filter { broad in
            guard let lower = broad.lower, lower < broad.upper else { return true }
            return !inside.contains { tight in
                guard let tightLower = tight.lower else { return false }
                return tightLower >= lower && tight.upper <= broad.upper
                    && (tightLower > lower || tight.upper < broad.upper)
            }
        }
        var start = windowStart
        var baseline = 0.0
        if let latest = narrowed.max(by: { lhs, rhs in
            if lhs.upper != rhs.upper { return lhs.upper < rhs.upper }
            return (lhs.lower ?? .distantPast) < (rhs.lower ?? .distantPast)
        }) {
            guard let lower = latest.lower, latest.upper >= lower,
                  latest.upper.timeIntervalSince(lower) <= refillTimeTolerance
            else { return .refillTimeUnknown }
            start = latest.upper
            // A sparse timeline and a reset receipt can bracket the same
            // drop differently. Use the tighter time evidence and the actual
            // post-reset reading when the timeline retained it.
            let observed = points.last(where: { $0.sampledAt == latest.upper })?.usedPercent
            let exact = latest.lower == latest.upper
            guard let measured = (exact ? latest.baseline : observed)
                ?? latest.baseline
                ?? inside.first(where: { $0.upper == latest.upper && $0.baseline != nil })?.baseline,
                  (0..<100).contains(measured)
            else { return .refillTimeUnknown }
            baseline = measured
        }

        // A refill could hide in a long silence; past the counting start,
        // the reads must not leave one.
        var last = start
        for point in points where point.sampledAt > start {
            if point.sampledAt.timeIntervalSince(last) > maximumObservationGap { return .refillTimeUnknown }
            last = point.sampledAt
        }
        if now.timeIntervalSince(last) > maximumObservationGap { return .refillTimeUnknown }
        return .from(start, baselineUsedPercent: baseline)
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
        sharedWithOtherAccount: Bool = false,
        countingStart: CountingStart? = nil
    ) -> QuotaCapacityEstimate {
        let windowStart: Date
        switch preflight(tool: tool, bucket: bucket, privacyMode: privacyMode,
                         sharedWithOtherAccount: sharedWithOtherAccount) {
        case .settled(let estimate): return estimate
        case .query(_, let start): windowStart = start
        }
        // The ledger was asked from the counting start, so coverage is judged
        // there too; `windowStart` stays the window's own for the caller.
        let start: Date
        let baseline: Double
        switch countingStart ?? .from(windowStart) {
        case .refillTimeUnknown:
            return .unreliable(.refilledMidWindow, usedPercent: bucket.usedPercent, windowStart: windowStart)
        case .from(let date, let usedAtStart):
            start = max(date, windowStart)
            baseline = usedAtStart
        }
        let used = bucket.usedPercent
        guard let usage else { return .unreliable(.ledgerUnavailable, usedPercent: used, windowStart: windowStart) }
        guard usage.syncedRequests == 0 || usage.syncedCoverageIsComplete,
              let earliest = usage.earliestUsageAt,
              earliest <= start.addingTimeInterval(coverageSlackSeconds)
        else { return .unreliable(.ledgerCoverage, usedPercent: used, windowStart: windowStart) }
        // Request rows on and after the floor day only; a window starting on
        // a folded day cannot be split out of that day's total.
        if let floor = usage.detailFloorDay, floor >= usage.windowStartDay {
            return .unreliable(.ledgerCoverage, usedPercent: used, windowStart: windowStart)
        }
        guard usage.requests > 0, usage.tokens > 0 else {
            return .unreliable(.noAttributedUsage, usedPercent: used, windowStart: windowStart)
        }
        let increase = used - baseline
        guard (0..<100).contains(baseline), increase >= minimumUsedPercent else {
            return .unreliable(.lowUsage, usedPercent: used, windowStart: windowStart)
        }
        // The provider rounds its reading. Divide by the measured increase
        // and let the signal floor above limit the resulting noise.
        let scale = 100 / increase
        let tokens = Int64((Double(usage.tokens) * scale).rounded(.down))
        let cost: Double? = usage.unpricedRequests == 0
            ? Double(usage.costMicros) / 1_000_000 * scale
            : nil
        return QuotaCapacityEstimate(tokens: tokens, costUSD: cost, usedPercent: used,
                                     windowStart: windowStart, unreliableReason: nil,
                                     includesSyncedUsage: usage.syncedRequests > 0,
                                     includesUnverifiedWriterUsage: usage.includesUnverifiedWriterUsage)
    }
}
