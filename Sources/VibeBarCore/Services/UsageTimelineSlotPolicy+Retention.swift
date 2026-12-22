import Foundation

// The slot policy lives in `VibeBarSyncKit` so a phone files synced samples
// into the same slots. The retention horizon reads the Mac's cost-data
// setting, so it stays here.
extension UsageTimelineSlotPolicy {
    /// Effective retention horizon: the natural horizon, further shortened when
    /// the user asked for a finite retention window.
    public static func retentionHorizonDays(windowSeconds: Int?, retentionDays: Int) -> Int {
        let natural = naturalRetentionDays(windowSeconds: windowSeconds)
        return CostDataSettings.isUnlimitedRetention(retentionDays)
            ? natural
            : min(natural, max(1, retentionDays))
    }
}
