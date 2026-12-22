import Foundation

/// Keeps pace/forecast overlays stable while the boundary refresher replaces
/// a just-expired provider snapshot. The scheduler reads again two minutes
/// after reset; allowing one extra minute prevents the bar from dropping all
/// of its predictive context during that bounded handoff without treating an
/// actually stale cache as a current cycle.
public enum QuotaWindowEvaluation {
    public static let postResetGraceSeconds: TimeInterval = 180

    package static func date(resetAt: Date, now: Date, allowsPostResetGrace: Bool) -> Date? {
        let remaining = resetAt.timeIntervalSince(now)
        if remaining > 0 { return now }
        guard allowsPostResetGrace else { return nil }
        guard remaining >= -postResetGraceSeconds else { return nil }
        return resetAt.addingTimeInterval(-1)
    }
}
