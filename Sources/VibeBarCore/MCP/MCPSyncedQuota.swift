import Foundation

extension MCPQuotaAccountDTO {
    public init(synced: DeviceSyncQuotaSnapshot, localQuota: AccountQuota? = nil, lastAttempted: Date? = nil,
                inFlight: Bool = false, localError: QuotaError? = nil) {
        let buckets = synced.buckets.map { bucket in
            MCPQuotaBucketDTO(id: bucket.id, title: bucket.title, shortLabel: bucket.shortLabel,
                groupTitle: bucket.groupTitle, usedPercent: bucket.usedPercent,
                remainingPercent: bucket.usedPercent.map { 100 - $0 },
                resetAt: bucket.resetAt, windowSeconds: bucket.windowSeconds, forecast: nil,
                notStarted: bucket.notStarted)
        }
        self.init(accountId: localQuota?.accountId ?? synced.accountHash, tool: synced.tool.rawValue,
                  company: synced.tool.vendorName, subProvider: localQuota.map(XSubscriptionPolicy.subProviderName(for:))
                    ?? XSubscriptionPolicy.subProviderName(for: AccountQuota(accountId: synced.accountHash, tool: synced.tool, buckets: [])), plan: synced.plan, email: localQuota?.email.map(EmailMasker.mask),
                  buckets: buckets, queriedAt: synced.fetchedAt, lastUpdated: synced.fetchedAt,
                  lastAttempted: lastAttempted, inFlight: inFlight, error: localError?.agentFacingMessage,
                  source: .init(device: synced.source, fetchedAt: synced.fetchedAt))
    }
}
