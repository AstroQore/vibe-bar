enum AntigravityRefillEvidence {
    /// A stationary clock and a partial usage drop can describe ordinary
    /// Antigravity readings. A standalone usage signal must clear at least
    /// 80% of the previous reading and either leave at most half a point
    /// after dropping half a point, or drop at least 20 points. The latter
    /// allows a refill followed by new usage between polls.
    static func isDecisiveDrop(previous: Double, current: Double) -> Bool {
        guard previous.isFinite, current >= 0, current <= previous * 0.2 else { return false }
        let drop = previous - current
        return drop >= 20 || (current <= 0.5 && drop >= 0.5)
    }

    /// Older builds kept both deadlines and readings when closing a cycle.
    /// This evidence survives even when the raw timeline has expired.
    static func isUncorroboratedStoredRefill(_ sample: SubscriptionWindowSample) -> Bool {
        guard sample.tool == .antigravity,
              sample.completionReason == .refillDetected,
              sample.creditRedemptionDate == nil,
              let details = sample.resetDetails,
              let deadline = details.previousResetAt, details.nextResetAt == deadline
        else { return false }
        return !isDecisiveDrop(previous: details.previousUsedPercent, current: details.nextUsedPercent)
    }
}
