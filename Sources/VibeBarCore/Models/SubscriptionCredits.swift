import CoreFoundation
import Foundation

/// Only numeric balances and deadlines may ride the quota cache. Never include
/// a top-up link, raw response, or account identity here.
public enum SubscriptionCredits: Codable, Hashable, Sendable {
    /// Native Codex credits have no dollar conversion.
    case codex(balance: Double)
    case claude(prepaidUSD: Double?, promotions: [Promotion])

    /// When the weekly reading lapses, its nested constraint must not
    /// survive alone even if its own reset would have come later.
    public static func currentPromotions(_ rows: [Promotion], at now: Date) -> [Promotion] {
        let current = rows.filter { $0.isCurrent(at: now) }
        if current.contains(where: { $0.kind == .duetWeekly }) { return current }
        return current.filter { $0.kind != .duetDaily }
    }

    /// The grant whose dollars belong under `bucket`. None once `synced`,
    /// another device's reading, supplies the bucket's percentage: these are
    /// this Mac's dollars, and an equal percentage does not make them the same.
    public func promotion(
        for bucket: QuotaBucket, at now: Date, synced: DeviceSyncQuotaSnapshot?
    ) -> Promotion? {
        guard case let .claude(_, promotions) = self else { return nil }
        if let synced, synced.source.isRemote,
           synced.buckets.contains(where: { $0.id == bucket.id && $0.usedPercent != nil }) { return nil }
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
