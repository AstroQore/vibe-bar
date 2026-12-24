import CoreFoundation
import Foundation

/// Only numeric balances and deadlines may ride the quota cache. Never include
/// a top-up link, raw response, or account identity here.
public enum SubscriptionCredits: Codable, Hashable, Sendable {
    /// Native Codex credits have no dollar conversion.
    case codex(balance: Double)
    case claude(prepaid: PrepaidCredits, promotions: [Promotion])

    private enum CodingKeys: String, CodingKey { case codex, claude }
    private enum CodexKeys: String, CodingKey { case balance }
    private enum ClaudeKeys: String, CodingKey { case prepaid, prepaidUSD, promotions }

    /// Caches written before the wallet had a state hold only `prepaidUSD`.
    /// One that is there was read with that snapshot, zero included: the old
    /// reader wrote zero only for a wallet the server reported as empty. Its
    /// absence meant either a failed read or an empty wallet without a
    /// currency, so it counts as unread. Neither ever costs the promotions
    /// beside it.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.codex) {
            let codex = try c.nestedContainer(keyedBy: CodexKeys.self, forKey: .codex)
            self = .codex(balance: try codex.decode(Double.self, forKey: .balance))
        } else {
            let claude = try c.nestedContainer(keyedBy: ClaudeKeys.self, forKey: .claude)
            var prepaid = PrepaidCredits.unread(.notRequested)
            if claude.contains(.prepaid) {
                prepaid = (try? claude.decode(PrepaidCredits.self, forKey: .prepaid)) ?? prepaid
            } else if let usd = try? claude.decode(Double.self, forKey: .prepaidUSD), usd.isFinite, usd >= 0 {
                prepaid = usd > 0 ? .available(usd: usd) : .empty
            }
            self = .claude(prepaid: prepaid,
                           promotions: try claude.decode([Promotion].self, forKey: .promotions))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .codex(let balance):
            var codex = c.nestedContainer(keyedBy: CodexKeys.self, forKey: .codex)
            try codex.encode(balance, forKey: .balance)
        case .claude(let prepaid, let promotions):
            var claude = c.nestedContainer(keyedBy: ClaudeKeys.self, forKey: .claude)
            try claude.encode(prepaid, forKey: .prepaid)
            // Still read by builds from before the state existed.
            if case .available(let usd) = prepaid { try claude.encode(usd, forKey: .prepaidUSD) }
            try claude.encode(promotions, forKey: .promotions)
        }
    }

    /// When the weekly reading lapses, its nested constraint must not
    /// survive alone even if its own reset would have come later.
    public static func currentPromotions(_ rows: [Promotion], at now: Date) -> [Promotion] {
        let current = rows.filter { $0.isCurrent(at: now) }
        if current.contains(where: { $0.kind == .duetWeekly }) { return current }
        return current.filter { $0.kind != .duetDaily }
    }

    /// The grant whose dollars belong under `bucket`. None when the drawn
    /// percentage is another device's reading: these are this Mac's dollars,
    /// and an equal percentage does not make them the same.
    public func promotion(for bucket: QuotaBucket, at now: Date) -> Promotion? {
        guard case let .claude(_, promotions) = self, !bucket.showsAnotherDevicesReading else { return nil }
        return Self.currentPromotions(promotions, at: now).first { $0.matches(bucket) }
    }

    public struct Promotion: Codable, Hashable, Sendable {
        public enum Kind: String, Codable, Sendable { case duetWeekly, duetDaily, cloud }
        public let kind: Kind
        public let limitUSD: Double
        public let remainingUSD: Double
        public let resetsAt: Date?
        public let expiresAt: Date?

        public var amount: QuotaAmount? {
            QuotaAmount(remaining: remainingUSD, limit: limitUSD, currencyCode: "USD")
        }

        public var bucketID: String? {
            switch kind {
            case .duetDaily: "duet_daily"
            case .duetWeekly: "duet_weekly"
            case .cloud: nil
            }
        }

        /// Duet uses two independent windows over the same grant. Cloud is
        /// a one-off balance. A final, truncated cycle has no next reset.
        var bucket: QuotaBucket? {
            guard let bucketID, let resetsAt, limitUSD > 0,
                  (0...limitUSD).contains(remainingUSD) else { return nil }
            let daily = kind == .duetDaily
            let title = daily ? "Daily" : "Weekly"
            var window = QuotaBucket(
                id: bucketID, title: title, shortLabel: "Duet \(title)",
                usedPercent: (limitUSD - remainingUSD) / limitUSD * 100,
                resetAt: resetsAt < (expiresAt ?? .distantFuture) ? resetsAt : nil,
                rawWindowSeconds: daily ? 86_400 : 604_800, groupTitle: "Duet"
            )
            window.grantExpiresAt = expiresAt
            return window
        }

        /// A synced percentage may be newer than the local dollar amount.
        /// Wire readings round percentages to four places and dates to seconds.
        public func matches(_ displayed: QuotaBucket) -> Bool {
            guard let bucket, bucket.id == displayed.id, displayed.hasPercentage,
                  abs(bucket.usedPercent - displayed.usedPercent) <= 0.000051 else { return false }
            return bucket.resetAt.map { floor($0.timeIntervalSince1970) }
                == displayed.resetAt.map { floor($0.timeIntervalSince1970) }
        }

        public func isCurrent(at now: Date) -> Bool {
            limitUSD > 0 && (0...limitUSD).contains(remainingUSD)
                && (resetsAt ?? .distantFuture) > now && (expiresAt ?? .distantFuture) > now
        }
    }

    /// Foundation bridges JSON booleans to NSNumber. Reject them so a flag
    /// cannot manufacture a balance of 0 or 1.
    static func amount(_ raw: Any?) -> Double? {
        let value: Double
        if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            value = number.doubleValue
        } else if let text = raw as? String, let number = Double(text) {
            value = number
        } else {
            return nil
        }
        return value.isFinite && value >= 0 ? value : nil
    }
}
