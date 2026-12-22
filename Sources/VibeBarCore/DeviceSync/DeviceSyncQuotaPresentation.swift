import Foundation

extension AppSettings {
    /// How old a successful quota reading may get before a card calls it
    /// stale: twice the refresh interval, never under five minutes. The
    /// cards' freshness line, the published `state` and the published
    /// `stale_after_seconds` all use this one value.
    public var quotaStaleAfterSeconds: Int { max(300, refreshIntervalSeconds * 2) }

    /// The quota arrangement this Mac publishes for viewers: the Overview's
    /// company order and visibility, the Misc page's order and visibility,
    /// the bar figure and the stale bound. Cheap — a handful of small
    /// arrays — and read once per sync tick, never per frame.
    public var deviceSyncQuotaPresentation: SyncQuotaPresentation {
        SyncQuotaPresentation(
            coreOrder: orderedCoreProviders,
            visibleCore: Set(visibleCoreProviderList),
            miscOrder: miscProviderInstances.map(\.tool),
            visibleMisc: Set(visibleMiscProviderList),
            displayMode: displayMode,
            staleAfterSeconds: quotaStaleAfterSeconds
        )
    }
}
