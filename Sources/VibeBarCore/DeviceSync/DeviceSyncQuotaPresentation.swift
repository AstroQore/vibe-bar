import Foundation

extension AppSettings {
    /// How old a successful quota reading may get before a card calls it
    /// stale: twice the refresh interval, never under five minutes. The
    /// cards' freshness line, the published `state` and the published
    /// `stale_after_seconds` all use this one value.
    public var quotaStaleAfterSeconds: Int { SyncQuotaPresentation.staleAfterSeconds(refreshInterval: refreshIntervalSeconds) }

    /// The quota arrangement this Mac publishes for viewers: the Overview's
    /// company order and visibility, the Misc page's order and visibility,
    /// the bar figure, the stale bound, and the sources switched off inside a
    /// shown company. Cheap — a handful of small arrays — and read once per
    /// sync tick, never per frame.
    ///
    /// - Parameter registry: names the buckets discovered at run time. The
    ///   wire hides a subscription whose credits stay on bucket by bucket,
    ///   because hiding the provider would take its credits along.
    public func deviceSyncQuotaPresentation(registry: QuotaFieldRegistry) -> SyncQuotaPresentation {
        let off = DisplayItemCatalog.all.filter { $0.isSurfaced && !isDisplayItemOn($0) }
        var providers = RetiredQuotaProviders.tools
        var buckets: [SyncQuotaHiddenBucket] = []
        var amounts: [SyncQuotaHiddenAmount] = []
        for item in off {
            for tool in item.tools {
                switch item.kind {
                case .product:
                    providers.insert(tool)
                case .subscriptionQuota:
                    let ids = item.bucketIDs ?? Set(MenuBarFieldCatalog.mergedFields(registry: registry).lazy
                        .filter { $0.tool == tool }.map(\.bucketId)
                        .filter { DisplayItemCatalog.item(tool: tool, bucketID: $0)?.id == item.id })
                    buckets += ids.sorted().map { .init(provider: tool.rawValue, target: .bucket($0)) }
                    if item.bucketIDs == nil { amounts.append(.init(provider: tool.rawValue, amountClass: .resetCredits)) }
                case .subscriptionCredits:
                    amounts.append(.init(provider: tool.rawValue, amountClass: .subscriptionCredits))
                // A console balance is read on this Mac and never published.
                case .apiCredits:
                    break
                }
            }
        }
        return SyncQuotaPresentation(
            coreOrder: orderedCoreProviders,
            visibleCore: Set(visibleCoreProviderList),
            miscOrder: miscProviderInstances.map(\.tool).filter { $0 != .typeSafe },
            visibleMisc: Set(visibleMiscProviderList).subtracting([.typeSafe]),
            displayMode: displayMode,
            staleAfterSeconds: quotaStaleAfterSeconds,
            hiddenProviders: providers,
            hiddenBuckets: buckets.isEmpty ? nil : buckets,
            hiddenAmounts: amounts.isEmpty ? nil : amounts
        )
    }
}

/// This Mac's decision that several of its accounts read one shared pool,
/// in local account ids; `DeviceSyncQuotaService.publish` turns it into the
/// record's `shared_pool` (`SyncQuotaSharedPool`) with the same account
/// hashes the record carries, so a viewer draws the pool once, as the
/// Overview's SpaceXSI card does, without re-deriving the decision.
public struct DeviceSyncQuotaSharedPool: Equatable, Sendable {
    public struct Row: Equatable, Sendable {
        /// `AccountIdentity.id` of a local account.
        public let accountID: String
        /// A bucket id, or nil for the whole account.
        public let bucket: String?

        public init(accountID: String, bucket: String? = nil) {
            self.accountID = accountID
            self.bucket = bucket
        }
    }

    public let name: String?
    public let row: Row
    public let percentFrom: Row?
    public let members: [Row]

    public init(name: String?, row: Row, percentFrom: Row? = nil, members: [Row]) {
        self.name = name
        self.row = row
        self.percentFrom = percentFrom
        self.members = members
    }

    /// Applies the SpaceXSI card's grouping rules to this Mac's own readings,
    /// so the published pool and the entries in the same record agree:
    ///
    /// - The X Subscription — the Grok account is unified
    ///   (`XSubscriptionPolicy`), or the legacy pairing resolves a pool
    ///   (`SharedPoolSummary.resolve`): one row, Grok's Weekly, under "X
    ///   Subscription", with Cursor's finer percentage in the legacy pairing;
    ///   Cursor's account is not drawn.
    /// - Otherwise, when Cursor is a unified seat whose `grok_bot_weekly` is
    ///   Grok's live Weekly (resets under 60 s apart): Grok draws the pool and
    ///   Cursor's Grok Bot row is not drawn.
    /// - Otherwise nil: every row is its own.
    ///
    /// - Parameters:
    ///   - grok: the Grok account's id and cached quota, and whether its
    ///     latest refresh failed.
    ///   - cursor: the same for Cursor's account, and whether it is configured.
    public static func spaceXAI(grok: (id: String, quota: AccountQuota?, refreshFailed: Bool)?,
                                cursor: (id: String, quota: AccountQuota?, refreshFailed: Bool, configured: Bool)?)
        -> DeviceSyncQuotaSharedPool? {
        guard let grok else { return nil }
        let poolBucket = "weekly", botBucket = "grok_bot_weekly"
        let unified = XSubscriptionPolicy.isUnified(grok: grok.quota)
        let shared = SharedPoolSummary.resolve(grok: grok.quota, cursor: cursor?.quota,
                                               cursorRefreshFailed: cursor?.refreshFailed ?? true)
        if unified || shared != nil {
            return .init(name: SyncQuotaSharedPool.xSubscriptionName, row: .init(accountID: grok.id, bucket: poolBucket),
                         percentFrom: !unified && shared != nil ? cursor.map { .init(accountID: $0.id, bucket: botBucket) } : nil,
                         members: cursor.map { [.init(accountID: $0.id)] } ?? [])
        }
        guard let cursor, let grokQuota = grok.quota, let cursorQuota = cursor.quota else { return nil }
        let grokHasLivePool = !grokQuota.buckets.isEmpty && grokQuota.error == nil && !grok.refreshFailed
        let cursorIsUnified = cursorQuota.error == nil && cursor.configured
            && !cursorQuota.buckets.contains { $0.id == "models" || $0.id == "other_models" }
        guard grokHasLivePool, cursorIsUnified, let grokReset = grokQuota.weeklyBucket?.resetAt,
              let cursorReset = cursorQuota.bucket(id: botBucket)?.resetAt,
              abs(grokReset.timeIntervalSince(cursorReset)) < 60 else { return nil }
        return .init(name: nil, row: .init(accountID: grok.id, bucket: poolBucket),
                     members: [.init(accountID: cursor.id, bucket: botBucket)])
    }
}
