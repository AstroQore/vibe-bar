import Foundation
import VibeBarCore

/// The compact countdown every tight surface draws for a bucket: the short
/// "Not started" for a window that has not begun, otherwise the countdown to
/// `QuotaBucket.countdownResetAt`. Nil when there is no reset to count to.
enum QuotaCountdownText {
    static func compact(for bucket: QuotaBucket?, now: Date) -> String? {
        guard let bucket else { return nil }
        if bucket.notStarted { return L10n.Quota.Window.notStartedShort }
        return ResetCountdownFormatter.string(from: bucket.countdownResetAt, now: now)
    }
}
