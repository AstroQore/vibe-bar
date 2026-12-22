import Foundation

/// Sync parser revisions advance independently of cache formats and history
/// corrections. Harnesses sharing a scanner share its monotonic revision.
struct UsageIdentityProjection {
    let version: Int
    let detailSince: Date

    init(_ tool: ToolType, now: Date) {
        switch tool {
        case .codex, .claude, .grok, .muse, .devin, .noQuotaHarness:
            version = 2  // Native request identity and Codex's header ID.
        default:
            version = 1  // Original ledger projection.
        }
        let calendar = Calendar(identifier: .gregorian)
        let today = calendar.startOfDay(for: now)
        detailSince = calendar.date(byAdding: .day, value: -UsageEventLedger.defaultDetailDays, to: today) ?? today
    }
}
