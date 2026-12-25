import Foundation

/// Which local harness is exactly one product of a shared pool.
///
/// A pool's product split comes from the provider (claude.ai's "usage by
/// product", grok.com's per-product credits) and speaks the quota axis; the
/// ledger speaks harnesses (`AGENTS.md` § 7.1). The two meet only where the
/// provider's product *is* a harness Vibe Bar scans, under the same name and
/// drawing on the same pool: Claude Code on Claude's Weekly, Grok Build on
/// the X Subscription's Weekly. Everything else — Claude Duet, Grok Bot
/// (sessions only, no tokens), Bugbot, Chat, Imagine, Cursor (whose cost comes
/// from an account-wide dashboard, not this Mac) — has no row and shows no
/// local figure.
public enum QuotaProductHarnessTable {
    public struct Entry: Sendable, Equatable {
        public let tool: ToolType
        public let bucketId: String
        /// The product label as the provider spells it.
        public let product: String
        public let harness: Harness
    }

    public static let entries: [Entry] = [
        Entry(tool: .claude, bucketId: "weekly", product: "Claude Code", harness: .claudeCode),
        Entry(tool: .grok, bucketId: "weekly", product: "Grok Build", harness: .grokBuild),
    ]

    public static func harness(tool: ToolType, bucketId: String, product: String) -> Harness? {
        entries.first {
            $0.tool == tool && $0.bucketId == bucketId
                && $0.product.caseInsensitiveCompare(product) == .orderedSame
        }?.harness
    }

    /// Every product of this bucket's split that has a harness, in the
    /// bucket's own order, each named once, under the label the breakdown
    /// draws (`QuotaShareBreakdown` reads a legacy cached label as today's).
    public static func matches(tool: ToolType, bucket: QuotaBucket) -> [(product: String, harness: Harness)] {
        var seen: Set<Harness> = []
        return (bucket.shares ?? []).compactMap { share in
            let label = SharedPoolSummary.legacyLabels[share.label] ?? share.label
            guard share.usedPercent > 0,
                  let harness = harness(tool: tool, bucketId: bucket.id, product: label),
                  seen.insert(harness).inserted
            else { return nil }
            return (label, harness)
        }
    }
}

/// What this Mac's ledger holds for one product of a pool, in the pool's
/// current window. Never scaled: it is what was logged here, a lower bound
/// of the product's use of the pool (other machines, the web and cloud
/// tasks are unseen).
public struct QuotaProductLocalUsage: Sendable, Equatable {
    public var tokens: Int64
    /// At API list prices; nil when any request in the window was unpriced.
    public var costUSD: Double?

    public init(tokens: Int64, costUSD: Double?) {
        self.tokens = tokens
        self.costUSD = costUSD
    }

    /// Where to count from, or nil when no local figure can be honest about
    /// this window. The same gates as the whole-window estimate, less the
    /// ones about dividing (low usage, a full window): privacy mode, a window
    /// not started or without a known start, another account of the provider
    /// in use alongside this one, and a refill at a time not known closely.
    public static func countingFrom(
        bucket: QuotaBucket,
        privacyMode: Bool,
        sharedWithOtherAccount: Bool,
        countingStart: QuotaCapacityEstimator.CountingStart
    ) -> Date? {
        guard !privacyMode, !sharedWithOtherAccount, !bucket.notStarted,
              bucket.hasPercentage, !bucket.hasRollingReset,
              let windowStart = QuotaCapacityEstimator.windowStart(for: bucket),
              case .from(let start, _) = countingStart
        else { return nil }
        return max(start, windowStart)
    }

    /// The figure from the ledger's answer, or nil when the ledger does not
    /// cover the counting start or holds nothing for the product.
    public static func make(usage: QuotaWindowLedgerUsage?, countingFrom start: Date) -> QuotaProductLocalUsage? {
        guard let usage,
              let earliest = usage.earliestUsageAt,
              earliest <= start.addingTimeInterval(QuotaCapacityEstimator.coverageSlackSeconds)
        else { return nil }
        if let floor = usage.detailFloorDay, floor >= usage.windowStartDay { return nil }
        guard usage.requests > 0, usage.tokens > 0 else { return nil }
        return QuotaProductLocalUsage(
            tokens: usage.tokens,
            costUSD: usage.unpricedRequests == 0 ? Double(usage.costMicros) / 1_000_000 : nil
        )
    }
}

/// Identity of one product's local figure: an account's bucket and the
/// product label as the provider spells it.
public struct QuotaProductUsageKey: Hashable, Sendable {
    public let accountId: String
    public let bucketId: String
    public let product: String

    public init(accountId: String, bucketId: String, product: String) {
        self.accountId = accountId
        self.bucketId = bucketId
        self.product = product
    }
}
