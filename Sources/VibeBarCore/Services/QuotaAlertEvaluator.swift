import Foundation

/// One account's quota as the alert evaluator sees it.
public struct QuotaAlertSnapshot: Sendable, Equatable {
    public var accountId: String
    public var tool: ToolType
    /// What the notification calls the account when the tool has several —
    /// already masked (`EmailMasker`). Nil names the provider alone.
    public var accountLabel: String?
    public var redemptionStarts: [String: Date] = [:]
    public var alertEpochs: [String: Date]
    public var buckets: [QuotaBucket]
    public var resetCredits: ResetCredits?
    /// A dollar balance, for providers that report one.
    public var balanceUSD: Double?
    /// When the provider answered with these numbers.
    public var queriedAt: Date
    /// The last refresh failed and these are the numbers kept from before.
    public var isRetainedAfterFailure: Bool

    public init(
        accountId: String,
        tool: ToolType,
        accountLabel: String? = nil,
        buckets: [QuotaBucket],
        alertEpochs: [String: Date] = [:],
        redemptionStarts: [String: Date] = [:],
        resetCredits: ResetCredits? = nil,
        balanceUSD: Double? = nil,
        queriedAt: Date,
        isRetainedAfterFailure: Bool = false
    ) {
        self.accountId = accountId
        self.tool = tool
        self.accountLabel = accountLabel
        self.buckets = buckets
        self.redemptionStarts = redemptionStarts
        self.alertEpochs = alertEpochs
        self.resetCredits = resetCredits
        self.balanceUSD = balanceUSD
        self.queriedAt = queriedAt
        self.isRetainedAfterFailure = isRetainedAfterFailure
    }
}

/// One thing to tell the user. Carries data, not words: the App composes
/// the localized title and body, so nothing here is stored in a language.
public struct QuotaAlert: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable {
        case usageThreshold
        case unusedBeforeReset
        case resetCreditsExpiring
        case lowBalance
    }

    public var kind: Kind
    public var accountId: String
    public var tool: ToolType
    public var accountLabel: String?
    public var bucketId: String?
    /// The bucket's contract labels; the App localizes them for display.
    public var bucketTitle: String?
    public var bucketGroupTitle: String?
    public var usedPercent: Double?
    public var threshold: Int?
    public var resetAt: Date?
    public var creditCount: Int?
    /// Nil in privacy mode: the alert then says the balance is low without
    /// the figure.
    public var balanceUSD: Double?
    public var balanceThresholdUSD: Double?
    /// The state key this alert was recorded under; stable per window cycle,
    /// so it also serves as the notification identifier.
    public var identifier: String
}

/// What was said already: one mark per (kind, account, window or credit,
/// threshold), with the window cycle it was said in.
public struct QuotaAlertState: Codable, Equatable, Sendable {
    public struct Mark: Codable, Equatable, Sendable {
        /// When the alert was recorded (sent, or silently baselined).
        public var at: Date
        /// The window's reset (or the credit's expiry) it was said for. Nil
        /// for a balance or a pool without a fixed deadline.
        public var cycle: Date?
        var lowCount: Int?
        var lastLow: Date?
        var firedUsage: Double?

        public init(at: Date, cycle: Date?) {
            self.at = at
            self.cycle = cycle
        }
    }

    public static let currentVersion = 1

    public var version: Int
    public var marks: [String: Mark]
    /// `"<kind>|<accountId>"` pairs evaluated at least once since the feature
    /// (or that kind) was switched on. The first evaluation of a pair records
    /// what is already true without announcing it.
    public var baselined: Set<String>

    public init(version: Int = QuotaAlertState.currentVersion, marks: [String: Mark] = [:], baselined: Set<String> = []) {
        self.version = version
        self.marks = marks
        self.baselined = baselined
    }

    public static let empty = QuotaAlertState()

    public var isEmpty: Bool { marks.isEmpty && baselined.isEmpty }
}

public struct QuotaAlertEvaluation: Sendable, Equatable {
    public var alerts: [QuotaAlert]
    public var state: QuotaAlertState
    public var stateChanged: Bool
}

/// Decides which quota alerts are due. Pure: no clock, no disk, no
/// notification center — the caller supplies all four.
///
/// Rules, in the order they apply to each account:
///
/// 1. **A reading that says nothing new neither alerts nor clears.** Numbers
///    kept through a failed refresh, and numbers older than `maxReadingAge`,
///    leave every mark of that account exactly as it was.
/// 2. **Once per cycle.** A window alert is keyed by account, bucket, kind
///    and (for thresholds) the threshold, and remembers the reset it was said
///    for. The same reset read again — within `sameCycleTolerance`, because
///    Codex quotes its reset from the read time — says nothing; a new reset
///    is a new cycle. A same-clock redemption starts a new segment.
///    Undated marks last until usage falls below the threshold.
/// 3. **The first look is silent.** The first evaluation of an (account,
///    kind) pair after the feature or the kind is switched on only records
///    what is already true: enabling alerts at 90% used does not send "80%"
///    and "90%" the same second, and neither does adding an account.
/// 4. **Muted providers record but never announce**, so unmuting is quiet.
/// 5. Windows that have **not started**, and windows whose reset has already
///    **passed**, never trigger a threshold or a renewal reminder.
public enum QuotaAlertEvaluator {
    public static let sameCycleTolerance: TimeInterval = 10 * 60
    /// How long marks of an account no longer read are kept.
    public static let forgottenAfter: TimeInterval = 40 * 24 * 60 * 60
    /// Shortest window a renewal reminder is sent for: longer than a day.
    public static let unusedReminderMinimumWindowSeconds = 86_400

    public static func evaluate(
        snapshots: [QuotaAlertSnapshot],
        settings: QuotaAlertSettings,
        state: QuotaAlertState,
        now: Date,
        maxReadingAge: TimeInterval,
        hidesSpendFigures: Bool = false
    ) -> QuotaAlertEvaluation {
        guard settings.enabled else {
            // Off forgets everything, so switching it back on starts with a
            // silent first look rather than with marks from another month.
            return QuotaAlertEvaluation(alerts: [], state: .empty, stateChanged: !state.isEmpty)
        }
        var next = state
        next.version = QuotaAlertState.currentVersion
        var alerts: [QuotaAlert] = []

        // A kind switched off forgets its marks and its first look.
        for kind in QuotaAlert.Kind.allCases where !isEnabled(kind, settings) {
            let prefix = kind.rawValue + "|"
            next.marks = next.marks.filter { !$0.key.hasPrefix(prefix) }
            next.baselined = next.baselined.filter { !$0.hasPrefix(prefix) }
        }

        for snapshot in snapshots where !RetiredQuotaProviders.contains(snapshot.tool) {
            let fresh = !snapshot.isRetainedAfterFailure
                && now.timeIntervalSince(snapshot.queriedAt) <= maxReadingAge
                && snapshot.queriedAt.timeIntervalSince(now) <= sameCycleTolerance
            guard fresh else { continue }
            // A fresh Kimi reading without Weekly can mean the plan retired it.
            if snapshot.tool == .kimi, !snapshot.buckets.contains(where: { $0.id == "kimi.weekly" }) {
                let windowKey = "|\(snapshot.accountId)|kimi.weekly"
                let thresholdPrefix = QuotaAlert.Kind.usageThreshold.rawValue + windowKey + "|"
                let reminderKey = QuotaAlert.Kind.unusedBeforeReset.rawValue + windowKey
                next.marks = next.marks.filter { key, _ in
                    !key.hasPrefix(thresholdPrefix) && key != reminderKey
                }
            }
            let muted = settings.isMuted(snapshot.tool)
            for kind in QuotaAlert.Kind.allCases where isEnabled(kind, settings) {
                let baselineKey = kind.rawValue + "|" + snapshot.accountId
                let silent = muted || !next.baselined.contains(baselineKey)
                let due: [QuotaAlert]
                switch kind {
                case .usageThreshold:
                    due = usageThresholdAlerts(snapshot, settings: settings, marks: &next.marks, now: now)
                case .unusedBeforeReset:
                    due = unusedBeforeResetAlerts(snapshot, settings: settings, marks: &next.marks, now: now)
                case .resetCreditsExpiring:
                    due = creditExpiryAlerts(snapshot, settings: settings, marks: &next.marks, now: now)
                case .lowBalance:
                    due = lowBalanceAlerts(
                        snapshot, settings: settings, marks: &next.marks, now: now,
                        hidesSpendFigures: hidesSpendFigures
                    )
                }
                next.baselined.insert(baselineKey)
                if !silent { alerts.append(contentsOf: due) }
            }
        }

        prune(&next, presentAccounts: Set(snapshots.map(\.accountId)), now: now)
        return QuotaAlertEvaluation(alerts: alerts, state: next, stateChanged: next != state)
    }

    static func isEnabled(_ kind: QuotaAlert.Kind, _ settings: QuotaAlertSettings) -> Bool {
        switch kind {
        case .usageThreshold: settings.usageThresholdsEnabled && !settings.usageThresholds.isEmpty
        case .unusedBeforeReset: settings.unusedBeforeResetEnabled
        case .resetCreditsExpiring: settings.resetCreditExpiryEnabled
        case .lowBalance: settings.lowBalanceEnabled
        }
    }

    static func sameCycle(_ a: Date?, _ b: Date?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return abs(a.timeIntervalSince(b)) < sameCycleTolerance
        default: return false
        }
    }

    // MARK: - Kinds

    private static func usageThresholdAlerts(
        _ snapshot: QuotaAlertSnapshot,
        settings: QuotaAlertSettings,
        marks: inout [String: QuotaAlertState.Mark],
        now: Date
    ) -> [QuotaAlert] {
        var out: [QuotaAlert] = []
        for bucket in snapshot.buckets where bucket.hasPercentage && !bucket.notStarted {
            // The numbers of a window that already ended belong to that
            // window; the next read will show the new one.
            if let resetAt = bucket.resetAt, resetAt <= now { continue }
            // Neither midnight nor a rolling window edge proves a refill.
            let cycle = bucket.hasRollingReset ? nil : bucket.resetAt
            let start = snapshot.redemptionStarts[bucket.id]
            var crossed: [(threshold: Int, key: String)] = []
            for threshold in settings.usageThresholds {
                let base = [QuotaAlert.Kind.usageThreshold.rawValue, snapshot.accountId, bucket.id, String(threshold)]
                    .joined(separator: "|")
                // Keep both groups through A→B→A. Existing marks use the
                // unsuffixed key. A group keeps its first anchor despite drift.
                let prefix = base + "|"
                // Two tolerance bands can overlap. Prefer the nearest
                // original deadline, breaking ties by the persisted key.
                let match = marks.filter { key, mark in
                    (key == base || key.hasPrefix(prefix)) && sameCycle(mark.cycle, cycle)
                }.min { lhs, rhs in
                    guard let cycle else { return lhs.key < rhs.key }
                    let left = abs(lhs.value.cycle?.timeIntervalSince(cycle) ?? 0)
                    let right = abs(rhs.value.cycle?.timeIntervalSince(cycle) ?? 0)
                    return (left, lhs.key) < (right, rhs.key)
                }
                if bucket.usedPercent < Double(threshold) {
                    guard let (key, mark) = match else { continue }
                    if cycle == nil {
                        marks[key] = nil
                    } else if snapshot.queriedAt > (mark.lastLow ?? mark.at) {
                        // Count distinct observations, never repeated evaluations
                        // of the same cached snapshot. Ignore brief provider dips.
                        let previous = mark.firedUsage ?? Double(threshold)
                        let material = SubscriptionHistoryStore.isMaterialRefill(
                            tool: snapshot.tool, previous: previous, peak: previous, current: bucket.usedPercent)
                        if material {
                            let count = (mark.lowCount ?? 0) + 1
                            if count >= 3 {
                                marks[key] = nil
                            } else {
                                marks[key]?.lowCount = count
                                marks[key]?.lastLow = snapshot.queriedAt
                            }
                        } else {
                            marks[key]?.lowCount = nil
                            marks[key]?.lastLow = nil
                        }
                    }
                    continue
                }
                if let match, start.map({ $0 <= match.value.at }) ?? true {
                    marks[match.key]?.lowCount = nil
                    marks[match.key]?.lastLow = nil
                    continue
                }
                let suffix = cycle.map { String($0.timeIntervalSince1970) } ?? "undated"
                let key = match?.key ?? (marks[base] == nil ? base : prefix + suffix)
                marks[key] = .init(at: now, cycle: match?.value.cycle ?? cycle)
                marks[key]?.firedUsage = bucket.usedPercent
                crossed.append((threshold, key))
            }
            // One read past two thresholds is one piece of news: the higher.
            guard let top = crossed.max(by: { $0.threshold < $1.threshold }) else { continue }
            out.append(QuotaAlert(
                kind: .usageThreshold, accountId: snapshot.accountId, tool: snapshot.tool,
                accountLabel: snapshot.accountLabel, bucketId: bucket.id, bucketTitle: bucket.title,
                bucketGroupTitle: bucket.groupTitle, usedPercent: bucket.usedPercent,
                threshold: top.threshold, resetAt: bucket.resetAt, creditCount: nil,
                balanceUSD: nil, balanceThresholdUSD: nil, identifier: top.key
            ))
        }
        return out
    }

    private static func unusedBeforeResetAlerts(
        _ snapshot: QuotaAlertSnapshot,
        settings: QuotaAlertSettings,
        marks: inout [String: QuotaAlertState.Mark],
        now: Date
    ) -> [QuotaAlert] {
        let lead = TimeInterval(settings.unusedBeforeResetLeadHours) * 3_600
        let minimumRemaining = Double(settings.unusedBeforeResetMinimumRemainingPercent)
        var out: [QuotaAlert] = []
        for bucket in snapshot.buckets where bucket.hasPercentage && !bucket.notStarted && !bucket.hasRollingReset {
            guard let window = bucket.rawWindowSeconds, window > unusedReminderMinimumWindowSeconds,
                  let resetAt = bucket.resetAt, resetAt > now, resetAt.timeIntervalSince(now) <= lead,
                  bucket.remainingPercent >= minimumRemaining
            else { continue }
            let key = [QuotaAlert.Kind.unusedBeforeReset.rawValue, snapshot.accountId, bucket.id].joined(separator: "|")
            if let mark = marks[key], sameCycle(mark.cycle, resetAt) { continue }
            marks[key] = .init(at: now, cycle: resetAt)
            out.append(QuotaAlert(
                kind: .unusedBeforeReset, accountId: snapshot.accountId, tool: snapshot.tool,
                accountLabel: snapshot.accountLabel, bucketId: bucket.id, bucketTitle: bucket.title,
                bucketGroupTitle: bucket.groupTitle, usedPercent: bucket.usedPercent, threshold: nil,
                resetAt: resetAt, creditCount: nil, balanceUSD: nil, balanceThresholdUSD: nil,
                identifier: key
            ))
        }
        return out
    }

    private static func creditExpiryAlerts(
        _ snapshot: QuotaAlertSnapshot,
        settings: QuotaAlertSettings,
        marks: inout [String: QuotaAlertState.Mark],
        now: Date
    ) -> [QuotaAlert] {
        guard let credits = snapshot.resetCredits, credits.availableCount > 0 else { return [] }
        let lead = TimeInterval(settings.resetCreditExpiryLeadHours) * 3_600
        let expiring = credits.spendable.map(\.expiresAt)
            .filter { $0 > now && $0.timeIntervalSince(now) <= lead }
        guard !expiring.isEmpty else { return [] }
        var newlyDue: [Date] = []
        for expiry in Set(expiring) {
            let key = [QuotaAlert.Kind.resetCreditsExpiring.rawValue, snapshot.accountId,
                       String(Int(expiry.timeIntervalSince1970))].joined(separator: "|")
            if marks[key] != nil { continue }
            marks[key] = .init(at: now, cycle: expiry)
            newlyDue.append(expiry)
        }
        guard let soonest = newlyDue.min() else { return [] }
        return [QuotaAlert(
            kind: .resetCreditsExpiring, accountId: snapshot.accountId, tool: snapshot.tool,
            accountLabel: snapshot.accountLabel, bucketId: nil, bucketTitle: nil, bucketGroupTitle: nil,
            usedPercent: nil, threshold: nil, resetAt: soonest, creditCount: expiring.count,
            balanceUSD: nil, balanceThresholdUSD: nil,
            identifier: [QuotaAlert.Kind.resetCreditsExpiring.rawValue, snapshot.accountId,
                         String(Int(soonest.timeIntervalSince1970))].joined(separator: "|")
        )]
    }

    private static func lowBalanceAlerts(
        _ snapshot: QuotaAlertSnapshot,
        settings: QuotaAlertSettings,
        marks: inout [String: QuotaAlertState.Mark],
        now: Date,
        hidesSpendFigures: Bool
    ) -> [QuotaAlert] {
        guard let balance = snapshot.balanceUSD, balance.isFinite else { return [] }
        let key = [QuotaAlert.Kind.lowBalance.rawValue, snapshot.accountId].joined(separator: "|")
        if balance > settings.lowBalanceThresholdUSD {
            // Topped up past the amount: the next fall is news again.
            marks.removeValue(forKey: key)
            return []
        }
        if marks[key] != nil { return [] }
        marks[key] = .init(at: now, cycle: nil)
        return [QuotaAlert(
            kind: .lowBalance, accountId: snapshot.accountId, tool: snapshot.tool,
            accountLabel: snapshot.accountLabel, bucketId: nil, bucketTitle: nil, bucketGroupTitle: nil,
            usedPercent: nil, threshold: nil, resetAt: nil, creditCount: nil,
            balanceUSD: hidesSpendFigures ? nil : balance,
            balanceThresholdUSD: hidesSpendFigures ? nil : settings.lowBalanceThresholdUSD,
            identifier: key
        )]
    }

    // MARK: - Pruning

    /// Drops what can never matter again: a credit mark once that credit has
    /// lapsed, a window mark whose cycle ended long ago, and every mark of an
    /// account no longer read for `forgottenAfter`.
    private static func prune(_ state: inout QuotaAlertState, presentAccounts: Set<String>, now: Date) {
        let horizon = now.addingTimeInterval(-forgottenAfter)
        state.marks = state.marks.filter { key, mark in
            let parts = key.split(separator: "|", omittingEmptySubsequences: false)
            if parts.first == Substring(QuotaAlert.Kind.resetCreditsExpiring.rawValue),
               let cycle = mark.cycle, cycle <= now {
                return false
            }
            if let cycle = mark.cycle, cycle < horizon { return false }
            let account = parts.count > 1 ? String(parts[1]) : ""
            if !presentAccounts.contains(account), mark.at < horizon { return false }
            return true
        }
    }
}
