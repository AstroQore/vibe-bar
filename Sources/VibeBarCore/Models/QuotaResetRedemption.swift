import Foundation

/// A reset credit spent (or, in the grants list, received) by one account.
public struct QuotaResetRedemption: Codable, Hashable, Sendable, Identifiable {
    public var accountId: String
    /// Nil on receipts written before other providers had credits: those
    /// were all Codex.
    public var tool: ToolType?
    public var credit: ResetCreditEvent
    public var id: String { accountId + ":" + credit.id }
    public var resolvedTool: ToolType { tool ?? .codex }
    public init(accountId: String, tool: ToolType? = nil, credit: ResetCreditEvent) {
        self.accountId = accountId; self.tool = tool; self.credit = credit
    }
}

/// The last per-credit inventory read for one account, which the next read
/// is compared against to infer a spent credit.
public struct ResetCreditInventory: Codable, Hashable, Sendable {
    public var observedAt: Date
    public var tokens: [ResetCreditToken]
    public init(observedAt: Date, tokens: [ResetCreditToken]) {
        self.observedAt = observedAt; self.tokens = tokens
    }
}

/// Composite key (accountId + bucketId) used by `QuotaService` to
/// expose subscription-history samples to SwiftUI views as one
/// dictionary. Bucket ids are stable across refreshes; account ids
/// are already privacy-preserving hashes.
public struct SubscriptionHistoryKey: Codable, Hashable, Sendable {
    public var accountId: String
    public var bucketId: String

    public init(accountId: String, bucketId: String) {
        self.accountId = accountId
        self.bucketId = bucketId
    }
}
