import Foundation

/// How the SpaceXSI family is presented once SpaceXSI bills the Grok account on
/// The X Subscription: one weekly pool shared by Grok (Chat, Imagine, Voice,
/// Bot, Build) and Cursor ("Cursor is now Grok Build"). Grok Bot and Cursor
/// then have no quota of their own — the Grok account's Weekly bucket is the
/// pool, and its `shares` are the split by product.
///
/// **The rule.** The Grok account's cached quota decides, never Cursor's:
///
/// 1. `AccountQuota.xSubscription` when the adapter recorded it
///    (`GrokQuotaAdapter.xSubscriptionFlag`: the credits JSON's
///    `isUnifiedBillingUser`, the subscription list's `BILLING_SYSTEM_COMMERCE`,
///    or the RPC's unified flag; a refresh that heard none of them keeps the
///    previous answer in `QuotaService`);
/// 2. otherwise, for a cache written before that field existed, a Weekly
///    bucket that carries product shares — the adapter attaches shares only
///    to unified accounts.
///
/// The last *successful* snapshot is read, so a failed Grok refresh does not
/// flip the family back to the legacy layout: the X Subscription card stays
/// and shows the error and freshness warning itself.
///
/// When unified, Cursor's account (`misc-cursor`) is a duplicate reader of
/// the same pool: it is not polled automatically, not drawn, not alerted on
/// and left out of MCP `quota.get` unless asked for by name. Its stored
/// data and Keychain items are left alone, and a manual refresh of it still
/// works. Without the flag every surface behaves as before.
public enum XSubscriptionPolicy {
    /// True when `grok` (the Grok account's last successful snapshot) is on
    /// The X Subscription's unified pool.
    public static func isUnified(grok: AccountQuota?) -> Bool {
        guard let grok, grok.tool == .grok else { return false }
        if let flag = grok.xSubscription { return flag }
        return grok.weeklyBucket?.shares?.isEmpty == false
    }

    /// The accounts the scheduler refreshes on its own: everything, minus
    /// Cursor's account while the pool it reads is already Grok's.
    public static func automaticallyPolledAccounts(
        _ accounts: [AccountIdentity],
        grok: AccountQuota?
    ) -> [AccountIdentity] {
        guard isUnified(grok: grok) else { return accounts }
        return accounts.filter { $0.tool != .cursor }
    }

    /// The accounts quota alerts and the shared-pool surfaces consider: the
    /// same subtraction, so a stale or failing Cursor seat never raises its
    /// own alert for the pool Grok's account already reports.
    public static func presentedAccounts(
        _ accounts: [AccountIdentity],
        grok: AccountQuota?
    ) -> [AccountIdentity] {
        automaticallyPolledAccounts(accounts, grok: grok)
    }

    /// The accounts MCP `quota.get` answers with. `requestedTools` is the
    /// caller's `tools` filter (`nil` = all). While unified, Cursor's account
    /// is returned only when the caller named `cursor` explicitly.
    public static func mcpQuotaAccounts(
        _ accounts: [AccountIdentity],
        requestedTools: [ToolType]?,
        grok: AccountQuota?
    ) -> [AccountIdentity] {
        let wanted = requestedTools.map(Set.init)
        let filtered = accounts.filter { wanted?.contains($0.tool) ?? true }
        guard isUnified(grok: grok), wanted?.contains(.cursor) != true else { return filtered }
        return filtered.filter { $0.tool != .cursor }
    }

    /// The SubProvider name a Grok account answers with on the quota axis.
    public static func subProviderName(for quota: AccountQuota) -> String {
        if quota.tool == .grok, isUnified(grok: quota) { return SharedPoolSummary.subProviderName }
        return quota.tool.quotaSubProviderName()
    }
}

extension SharedPoolSummary {
    /// The pool of a Grok account on The X Subscription, from Grok's own
    /// Weekly alone: Cursor is not read. `nil` when `grok` is not unified or
    /// has no Weekly with a percentage.
    public static func make(unifiedGrok grok: AccountQuota?) -> SharedPoolSummary? {
        guard XSubscriptionPolicy.isUnified(grok: grok),
              let weekly = grok?.weeklyBucket, weekly.hasPercentage
        else { return nil }
        return SharedPoolSummary(bucket: weekly, members: Self.members(from: weekly.shares ?? []))
    }

    /// The one decision every surface shares. A unified Grok account is the
    /// pool by itself; otherwise the legacy pairing of Grok and a unified
    /// Cursor seat (`make(grok:cursor:)`), only while Cursor's latest
    /// refresh succeeded.
    public static func resolve(
        grok: AccountQuota?,
        cursor: AccountQuota?,
        cursorRefreshFailed: Bool
    ) -> SharedPoolSummary? {
        if XSubscriptionPolicy.isUnified(grok: grok) {
            return make(unifiedGrok: grok)
        }
        guard !cursorRefreshFailed else { return nil }
        return make(grok: grok, cursor: cursor)
    }
}
