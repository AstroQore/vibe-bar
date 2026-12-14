import Foundation

/// Unhashed fields for the sync protocol. The harness namespaces the tuple
/// and the sync layer owns its encoding and hash.
public struct UsageNativeIdentity: Codable, Equatable, Sendable {
    public let kind: String
    public let ids: [String]

    init?(_ kind: String, _ ids: String?...) {
        let recorded = ids.compactMap { $0 }
        guard !recorded.isEmpty, recorded.count == ids.count,
              recorded.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { return nil }
        self.kind = kind
        self.ids = recorded
    }
}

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
