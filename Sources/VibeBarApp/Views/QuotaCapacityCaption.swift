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
    struct Caption {
        let text: String
        let help: String
    }

    static func text(
        environment: AppEnvironment,
        accountId: String?,
        bucket: QuotaBucket
    ) -> Caption? {
        guard let accountId else { return nil }
        let key = SubscriptionHistoryKey(accountId: accountId, bucketId: bucket.id)
        return environment.currentCapacityEstimate(for: key, bucket: bucket).flatMap(format)
    }

    static func format(_ estimate: QuotaCapacityEstimate) -> Caption? {
        guard estimate.isReliable, let tokens = estimate.tokens else { return nil }
        let tokenText = UsageFormatting.compactTokens(tokens)
        let costText = estimate.costUSD.map { UsageFormatting.compactUSD(Int64(($0 * 1_000_000).rounded())) }
        if estimate.includesSyncedUsage {
            let text = costText.map { L10n.Quota.Capacity.syncedEstimate(tokens: tokenText, cost: $0) }
                ?? L10n.Quota.Capacity.syncedEstimateTokensOnly(tokens: tokenText)
            let help = [L10n.Quota.Capacity.syncedHelp]
                + (estimate.includesUnverifiedWriterUsage ? [L10n.Quota.Capacity.unverifiedWriter] : [])
            return Caption(text: text, help: help.joined(separator: "\n"))
        }
        let localText = costText.map { L10n.Quota.Capacity.estimate(tokens: tokenText, cost: $0) }
            ?? L10n.Quota.Capacity.estimateTokensOnly(tokens: tokenText)
        return Caption(text: localText, help: L10n.Quota.Capacity.localOnlyHelp)
    }
}
