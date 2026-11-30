import SwiftUI
import VibeBarCore

/// The whole-window estimate as one caption, shared by a provider page's
/// card and the Overview row so the two can never word it differently.
/// A dictionary read: the ledger query ran after the refresh
/// (`AppEnvironment.scheduleCapacityEstimates`).
@MainActor
enum QuotaCapacityCaption {
    /// `nil` unless the estimate is reliable — an unreliable one says
    /// nothing on screen (MCP's `capacityEstimate` carries the reason).
    static func text(
        environment: AppEnvironment,
        accountId: String?,
        bucketId: String
    ) -> String? {
        guard let accountId,
              let estimate = environment.capacityEstimates[
                  SubscriptionHistoryKey(accountId: accountId, bucketId: bucketId)
              ],
              estimate.isReliable,
              let tokens = estimate.tokens
        else { return nil }
        let tokenText = UsageFormatting.compactTokens(tokens)
        guard let cost = estimate.costUSD else {
            return L10n.Quota.Capacity.estimateTokensOnly(tokens: tokenText)
        }
        return L10n.Quota.Capacity.estimate(
            tokens: tokenText,
            cost: UsageFormatting.compactUSD(Int64((cost * 1_000_000).rounded()))
        )
    }
}
