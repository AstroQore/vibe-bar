import Foundation
import VibeBarCore

extension SharedPoolSummary {
    /// The X Subscription's pool from the app's live quotas, through the one
    /// decision in Core (`SharedPoolSummary.resolve(grok:cursor:cursorRefreshFailed:)`):
    /// a Grok account on The X Subscription is the pool by itself; otherwise
    /// the legacy pairing with a unified Cursor seat, and only while Cursor's
    /// latest refresh succeeded — its last snapshot stays cached with the
    /// error recorded beside it, and a pool drawn from that stale figure
    /// would hide both. Every surface that collapses the SpaceXAI family into
    /// one pool goes through here, so they agree.
    @MainActor
    static func resolve(environment: AppEnvironment) -> SharedPoolSummary? {
        let quotaService = environment.quotaService
        guard let grokAccount = environment.account(for: .grok) else { return nil }
        let cursorAccount = environment.account(for: .cursor)
        return SharedPoolSummary.resolve(
            grok: quotaService.cachedQuota(for: grokAccount.id),
            cursor: cursorAccount.flatMap { quotaService.cachedQuota(for: $0.id) },
            cursorRefreshFailed: cursorAccount.map { quotaService.lastErrorByAccount[$0.id] != nil } ?? true
        )
    }
}

extension AppEnvironment {
    /// The Grok account's last successful snapshot.
    var grokQuotaForXSubscription: AccountQuota? {
        guard let grok = account(for: .grok) else { return nil }
        return quotaService.cachedQuota(for: grok.id)
    }

    /// True while the Grok account is on The X Subscription
    /// (`XSubscriptionPolicy.isUnified`): Cursor and Grok Bot are then part
    /// of Grok's pool and have no rows, polling or alerts of their own.
    var isXSubscriptionUnified: Bool {
        XSubscriptionPolicy.isUnified(grok: grokQuotaForXSubscription)
    }
}

extension AppEnvironment {
    /// The SpaceXAI card's pool decision for device sync, from the inputs
    /// `GrokCombinedCard` reads (`DeviceSyncQuotaSharedPool.spaceXAI`). Read
    /// once per sync tick, never per frame.
    func deviceSyncQuotaSharedPool() -> DeviceSyncQuotaSharedPool? {
        let grok = account(for: .grok)
        let cursor = account(for: .cursor)
        return DeviceSyncQuotaSharedPool.spaceXAI(
            grok: grok.map { (id: $0.id, quota: quotaService.cachedQuota(for: $0.id),
                              refreshFailed: quotaService.lastErrorByAccount[$0.id] != nil) },
            cursor: cursor.map { (id: $0.id, quota: quotaService.cachedQuota(for: $0.id),
                                  refreshFailed: quotaService.lastErrorByAccount[$0.id] != nil,
                                  configured: $0.source != .notConfigured) })
    }
}
