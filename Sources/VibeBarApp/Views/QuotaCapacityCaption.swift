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
        return environment.currentCapacityCaption(for: key, bucket: bucket)
    }

    static func format(_ estimate: QuotaCapacityEstimate) -> Caption? {
        guard estimate.isReliable, let tokens = estimate.tokens else { return nil }
        let tokenText = UsageFormatting.compactTokens(tokens)
        let costText = estimate.costUSD.map { UsageFormatting.compactUSD(Int64(($0 * 1_000_000).rounded())) }
        if estimate.includesSyncedUsage {
            // The current quota strings expressly describe a local-only
            // estimate. Reuse the catalog's unit and lower-bound format.
            let tokenBound = L10n.Workbench.Sessions.Meta.costLowerBound(
                cost: L10n.Usage.Activity.tokensShort(tokens: tokenText)
            )
            let parts = [tokenBound] + (costText.map { [L10n.Workbench.Sessions.Meta.costLowerBound(cost: $0)] } ?? [])
            let formatter = ListFormatter()
            formatter.locale = AppLocale.current
            let values = formatter.string(from: parts) ?? tokenBound
            // Reuse just the localized whole-window heading of the local
            // template without carrying its local-only source qualifier.
            let template = L10n.Quota.Capacity.estimateTokensOnly(tokens: tokenText)
            let heading = template.range(of: tokenText).map { String(template[..<$0.lowerBound]) } ?? ""
            let approximation = L10n.Workbench.Sessions.Meta.costEstimate(cost: "")
                .trimmingCharacters(in: .whitespaces)
            let prefix = heading.trimmingCharacters(in: .whitespaces)
            let label = !approximation.isEmpty && prefix.hasSuffix(approximation)
                ? String(prefix.dropLast(approximation.count)).trimmingCharacters(in: .whitespaces)
                : prefix
            let provenance = estimate.includesUnverifiedWriterUsage ? [L10n.Settings.DeviceSync.Role.writer] : []
            return Caption(text: [label, values].filter { !$0.isEmpty }.joined(separator: " "),
                           help: ([L10n.Workbench.Sessions.Meta.costHelp] + provenance).joined(separator: "\n"))
        }
        let localText = costText.map { L10n.Quota.Capacity.estimate(tokens: tokenText, cost: $0) }
            ?? L10n.Quota.Capacity.estimateTokensOnly(tokens: tokenText)
        return Caption(text: localText, help: L10n.Quota.Capacity.help)
    }
}
