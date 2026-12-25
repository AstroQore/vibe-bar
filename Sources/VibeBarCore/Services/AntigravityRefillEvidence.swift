import Foundation

enum AntigravityRefillEvidence {
    /// A large drop can be a refill followed by new usage between polls.
    /// A smaller drop to near empty must still exceed low-usage jitter.
    static func isDecisiveDrop(previous: Double, current: Double) -> Bool {
        guard previous.isFinite, current.isFinite, current >= 0 else { return false }
        let drop = previous - current
        return drop >= 20 || (current <= 0.5 && drop >= 5)
    }

    static func isSameNominalBoundary(_ lhs: Date?, _ rhs: Date?) -> Bool {
        guard let lhs, let rhs else { return false }
        return abs(lhs.timeIntervalSince(rhs)) <= 60
    }

    /// Older builds kept both deadlines and readings when closing a cycle.
    /// This evidence survives even when the raw timeline has expired.
    static func isUncorroboratedStoredRefill(_ sample: SubscriptionWindowSample) -> Bool {
        guard sample.tool == .antigravity,
              sample.completionReason == .refillDetected,
              sample.creditRedemptionDate == nil,
              let details = sample.resetDetails,
              isSameNominalBoundary(details.previousResetAt, details.nextResetAt)
        else { return false }
        return !isDecisiveDrop(previous: details.previousUsedPercent, current: details.nextUsedPercent)
    }

    /// Without before-and-after readings, the successor must corroborate
    /// that this low-usage boundary belongs to the same window.
    static func isLowUsageLegacyRefill(_ sample: SubscriptionWindowSample) -> Bool {
        sample.tool == .antigravity
            && sample.completionReason == .refillDetected
            && sample.creditRedemptionDate == nil
            && sample.resetKind != .onSchedule
            && sample.resetKind != .earlyClockRestarted
            && sample.resetDetails == nil
            && sample.lastUsedPercent < 5
    }
}
