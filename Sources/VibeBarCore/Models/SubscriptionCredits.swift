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

    public struct Promotion: Codable, Hashable, Sendable {
        public enum Kind: String, Codable, Sendable { case duetWeekly, duetDaily, cloud }
        public let kind: Kind
        public let limitUSD: Double
        public let remainingUSD: Double
        public let resetsAt: Date?
        public let expiresAt: Date?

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
