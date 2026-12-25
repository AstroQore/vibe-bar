import Foundation

/// How much of a bucket's used percent one product accounts for, on the
/// bucket's own scale (the shares sum to `usedPercent`). A share is a
/// decomposition, not an allowance: it has no remaining value, no pace and
/// no forecast, which is why it is a caption on its bucket rather than a
/// bucket of its own.
public struct QuotaBucketShare: Codable, Hashable, Sendable {
    public var label: String
    public var usedPercent: Double

    public init(label: String, usedPercent: Double) {
        self.label = VisibleSecretRedactor.redact(label) ?? ""
        self.usedPercent = usedPercent.isFinite ? max(0.0, min(100.0, usedPercent)) : 0
    }
}

public struct QuotaBucket: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var shortLabel: String
    public var usedPercent: Double
    public var resetAt: Date?
    /// A promotional grant can expire without another reset.
    public var grantExpiresAt: Date?
    public var rawWindowSeconds: Int?
    public var groupTitle: String?
    public var quantity: QuotaQuantity?
    /// The absolute figures behind `usedPercent`, when the provider reports
    /// them. A locally counted or learned allowance stays in `quantity`.
    public var amount: QuotaAmount?
    /// True once another device's reading supplied the percentage this value
    /// draws (`dropLocalFigures`). It travels with the bucket so whatever is
    /// written under the bar asks the row itself, not which reading some
    /// selection would pick. Never stored: a decoded bucket is a reading.
    public internal(set) var showsAnotherDevicesReading = false
    /// True when `resetAt` is the moment this bucket's count next *falls*
    /// rather than the moment its cycle ends.
    ///
    /// A trailing-window count has no cycle: every message that ages out
    /// returns one unit and moves the date, so a deadline that advanced
    /// says nothing happened except time passing. It is exactly what pace
    /// and forecast need, and exactly what the cycle history must not see —
    /// `SubscriptionHistoryStore` would read each expiry as a completed
    /// cycle and fill the reset history with them.
    public var hasRollingReset: Bool
    /// The used percent broken down by product, when the provider reports
    /// one (Grok's X Subscription pool: Build, Chat). Nil for every other
    /// bucket and for every bucket cached before this field existed.
    public var shares: [QuotaBucketShare]?
    /// True when the provider reports this rolling window as not yet begun:
    /// Claude's and Codex's 5-hour and weekly windows start counting at the
    /// account's first request after a reset, and until then the provider
    /// reports no running window (see `QuotaWindowStart` for the exact rules,
    /// which are per provider and never inferred for anyone else).
    ///
    /// Distinct from "no data" (the bucket would be missing or the read
    /// failed) and from "0% used and counting" (the window has a real reset).
    /// A not-started window has no countdown, no pace and no forecast; Codex
    /// still reports a `resetAt` for it — always a whole window from the
    /// moment of the read — which is kept as reported but never drawn.
    public var notStarted: Bool

    /// The reset a countdown may be drawn to: `resetAt`, except for a window
    /// that has not started, where the provider's quote ("a whole window from
    /// now", Codex) is no deadline at all. Every surface that formats a reset
    /// countdown or a reset time reads this rather than `resetAt` — cards,
    /// mini windows, menu-bar fields, the Resets page, e-ink rows — so a
    /// not-started window cannot leak a countdown anywhere.
    public var countdownResetAt: Date? { notStarted ? nil : resetAt }

    public var hasPercentage: Bool { quantity.map { $0.usedPercent != nil } ?? true }
    public var supportsForecast: Bool { hasPercentage }

    public init(
        id: String,
        title: String,
        shortLabel: String,
        usedPercent: Double,
        resetAt: Date? = nil,
        rawWindowSeconds: Int? = nil,
        groupTitle: String? = nil,
        quantity: QuotaQuantity? = nil,
        hasRollingReset: Bool = false,
        shares: [QuotaBucketShare]? = nil,
        notStarted: Bool = false,
        amount: QuotaAmount? = nil
    ) {
        self.amount = amount
        self.notStarted = notStarted
        self.hasRollingReset = hasRollingReset
        self.shares = shares.flatMap { $0.isEmpty ? nil : $0 }
        self.quantity = quantity
        self.id = id
        self.title = VisibleSecretRedactor.redact(title) ?? ""
        self.shortLabel = Self.expandedWindowLabel(
            VisibleSecretRedactor.redact(shortLabel) ?? "",
            bucketId: id
        )
        // Swift's `min/max` on Double pass NaN through unchanged in
        // one ordering and trap it in the other, so a non-finite
        // value here would silently end up as 100% — a much louder
        // bug than treating it as zero (the parser shouldn't have
        // produced a non-finite percent in the first place).
        let resolvedPercent = quantity?.usedPercent ?? usedPercent
        self.usedPercent = resolvedPercent.isFinite ? max(0.0, min(100.0, resolvedPercent)) : 0
        self.resetAt = resetAt
        self.rawWindowSeconds = rawWindowSeconds
        self.groupTitle = VisibleSecretRedactor.redact(groupTitle)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case shortLabel
        case usedPercent
        case resetAt
        case grantExpiresAt
        case rawWindowSeconds
        case groupTitle
        case quantity
        case amount
        case hasRollingReset
        case shares
        case notStarted
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            title: try container.decode(String.self, forKey: .title),
            shortLabel: try container.decode(String.self, forKey: .shortLabel),
            usedPercent: try container.decode(Double.self, forKey: .usedPercent),
            resetAt: try container.decodeIfPresent(Date.self, forKey: .resetAt),
            rawWindowSeconds: try container.decodeIfPresent(Int.self, forKey: .rawWindowSeconds),
            groupTitle: try container.decodeIfPresent(String.self, forKey: .groupTitle),
            quantity: try container.decodeIfPresent(QuotaQuantity.self, forKey: .quantity),
            hasRollingReset: try container.decodeIfPresent(Bool.self, forKey: .hasRollingReset) ?? false,
            shares: try container.decodeIfPresent([QuotaBucketShare].self, forKey: .shares),
            notStarted: try container.decodeIfPresent(Bool.self, forKey: .notStarted) ?? false,
            amount: try container.decodeIfPresent(QuotaAmount.self, forKey: .amount)
        )
        grantExpiresAt = try container.decodeIfPresent(Date.self, forKey: .grantExpiresAt)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(shortLabel, forKey: .shortLabel)
        try container.encode(usedPercent, forKey: .usedPercent)
        try container.encodeIfPresent(resetAt, forKey: .resetAt)
        try container.encodeIfPresent(grantExpiresAt, forKey: .grantExpiresAt)
        try container.encodeIfPresent(rawWindowSeconds, forKey: .rawWindowSeconds)
        try container.encodeIfPresent(groupTitle, forKey: .groupTitle)
        try container.encodeIfPresent(quantity, forKey: .quantity)
        try container.encodeIfPresent(amount, forKey: .amount)
        // Absent means false, which is what every bucket written before this
        // was; only the buckets that carry one pay a key.
        if hasRollingReset { try container.encode(true, forKey: .hasRollingReset) }
        try container.encodeIfPresent(shares, forKey: .shares)
        // Same rule as `hasRollingReset`: absent means false.
        if notStarted { try container.encode(true, forKey: .notStarted) }
    }

    /// Quota-window names are ordinary UI copy, not telemetry codes. Keep
    /// provider/parser compatibility inside the adapters while guaranteeing
    /// that every newly parsed or cache-restored bucket exposes full words to
    /// the app surfaces.
    private static func expandedWindowLabel(_ label: String, bucketId: String) -> String {
        if bucketId == "five_hour" { return "5 Hours" }
        if bucketId == "weekly" { return "Weekly" }
        return label
            .split(separator: " ", omittingEmptySubsequences: false)
            .map { component in
                switch component.lowercased() {
                case "5h": return "5 Hours"
                case "wk": return "Weekly"
                case "mo", "month": return "Monthly"
                default: return String(component)
                }
            }
            .joined(separator: " ")
    }

    public var remainingPercent: Double {
        max(0.0, min(100.0, 100.0 - usedPercent))
    }

    public func displayPercent(_ mode: DisplayMode) -> Double {
        switch mode {
        case .remaining: return remainingPercent
        case .used: return usedPercent
        }
    }

    /// Provider-aware display normalization. Cursor's current dashboard labels
    /// any positive sub-1% pool as `1% used`; keep the stored observation exact
    /// for history/forecast math while matching that visible contract.
    public func displayPercent(_ mode: DisplayMode, tool: ToolType) -> Double {
        let displayedUsed = tool == .cursor && usedPercent > 0 && usedPercent < 1
            ? 1
            : usedPercent
        switch mode {
        case .remaining: return max(0, min(100, 100 - displayedUsed))
        case .used: return displayedUsed
        }
    }
}
