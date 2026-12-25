import Foundation

/// Synced quota accounts arranged the way the Mac's Overview and Misc page
/// arrange them: companies in the user's order, a company's members in its
/// card's order, each member's headline rows before its titled groups, and
/// the titles the Mac draws. Pure: the same accounts, presentation and `now`
/// always give the same layout, so a client can compute it once per data
/// change, off the main thread, and draw from it.
///
/// Four sections say where an account belongs relative to the Mac:
/// - `primary` — a company the Mac shows on its Overview;
/// - `misc` — a misc-page provider the Mac shows (or, when no Mac published
///   its visibility, every misc provider — the Mac keeps them off its
///   Overview either way);
/// - `notVisibleOnMac` — a company or provider the Mac's user turned off, or
///   a provider the Mac hides on its own (`SyncQuotaPresentation.hiddenProviders`:
///   ChatGPT Chat while its switch is off);
/// - `notUpdatedRecently` — visible, but last read longer ago than
///   `recentWindow`, so it should not stand for the account's current state.
///
/// One company can appear in two sections when its members differ (a fresh
/// Codex reading beside a months-old ChatGPT Chat one). A pool a Mac draws
/// once (`SyncQuotaSharedPool`) is one member here too, and the OpenAI card
/// carries one plan badge when its sources agree (`Company.plan`).
public struct SyncQuotaLayout: Sendable, Equatable {
    public enum Section: String, Sendable, Equatable, CaseIterable {
        case primary, misc, notVisibleOnMac, notUpdatedRecently
    }

    /// The freshness line a Mac's card would draw for a member.
    public enum Freshness: String, Sendable, Equatable {
        /// No warning.
        case current
        /// Older than the publisher's stale bound ("Updated N ago").
        case stale
        /// The publisher's last refresh failed; the rows are the last good reading.
        case refreshFailed
        /// The account needs the person; the Mac leads with the error and dims the rows.
        case needsSignIn
    }

    public struct Row: Sendable, Equatable, Identifiable {
        public let tool: ToolType
        public let bucket: SyncViewQuotaBucket
        /// The current money figure for the row. The bucket also carries any usable older amount for details.
        public let money: SyncViewAmount<SyncQuotaMoney>?
        public let windowEstimate: SyncQuotaWindowEstimateSource?
        /// The row's title inside its card, localized:
        /// `QuotaGroupLabelLocalizer.displayComposed(bucket.title)`.
        public let title: String
        /// The localized group header the row sits under, nil for a headline row.
        public let groupTitle: String?
        /// The L2 SubProvider the row belongs to ("Claude", "ChatGPT", "Grok Bot").
        public let subProvider: String
        /// The row's name shown alone (a hero cell, a widget, VoiceOver):
        /// "<SubProvider> · <group> · <title>", empty parts left out —
        /// "Claude · Sonnet · Weekly", "ChatGPT · 5 Hours".
        public let composedTitle: String
        /// The name for a tight space: "<SubProvider> <short label>" —
        /// "Claude Sonnet wk".
        public let shortTitle: String
        /// Stable across reloads; the same key a client stores for a
        /// widget selection: `tool/account/bucket`.
        public let id: String

        public init(tool: ToolType, bucket: SyncViewQuotaBucket, title: String, groupTitle: String?,
                    subProvider: String, composedTitle: String, shortTitle: String, id: String,
                    money: SyncViewAmount<SyncQuotaMoney>? = nil, windowEstimate: SyncQuotaWindowEstimateSource? = nil) {
            self.tool = tool
            self.bucket = bucket
            self.title = title
            self.groupTitle = groupTitle
            self.subProvider = subProvider
            self.composedTitle = composedTitle
            self.shortTitle = shortTitle
            self.id = id
            self.money = money
            self.windowEstimate = windowEstimate
        }

        /// The figure the Mac draws for `mode`, with the Mac's provider rules
        /// (Cursor shows a positive sub-1% pool as 1%); nil when the
        /// provider reported no percentage (draw it indeterminate).
        public func displayPercent(_ mode: DisplayMode) -> Double? {
            guard let used = bucket.usedPercent else { return nil }
            return QuotaBucket(id: bucket.id, title: bucket.title, shortLabel: bucket.shortLabel, usedPercent: used)
                .displayPercent(mode, tool: tool)
        }
    }

    public struct Group: Sendable, Equatable, Identifiable {
        /// Localized; draw it as the group's header.
        public let title: String
        public let rows: [Row]
        public var id: String { title }
    }

    public struct Member: Sendable, Equatable, Identifiable {
        /// Display identity and percentages. Read amounts from `amounts` and `rows`. Use `forecast(forBucketID:lanes:activity:now:allowsPostResetGrace:)` for prediction.
        public let account: SyncViewQuotaAccount
        /// The L2 row title inside the company card: "ChatGPT" for both
        /// OpenAI sources, "Grok Bot" for Cursor's Grok Bot pool, the Mac's
        /// name for a shared pool it drew once ("X Subscription"), otherwise
        /// the tool's SubProvider.
        public let subProvider: String
        /// When one OpenAI card holds both sources, which one this is
        /// ("Codex" or "chatgpt.com"), as the Mac labels them; else nil.
        public let sourceLabel: String?
        /// The plan badge: the Mac's own when published, else the raw plan
        /// in the default format; nil when the company carries one badge for
        /// the card (`Company.plan`).
        public let plan: String?
        public let freshness: Freshness
        /// Rows with no group title, in the publisher's order.
        public let headline: [Row]
        /// Titled groups, in the order each first appears.
        public let groups: [Group]
        /// Display fold before shared pools, with identity and forecast inputs only.
        public let foldedAccount: FoldedAccount
        /// The shared-pool decision actually applied to this member, including its original account IDs.
        public let sharedPool: SyncQuotaSharedPool?

        /// Account-level amounts from the original readings, newest reading first.
        public let amounts: [SyncViewAccountAmounts]

        public init(account: SyncViewQuotaAccount, subProvider: String, sourceLabel: String?, plan: String?,
                    freshness: Freshness, headline: [Row], groups: [Group], foldedAccount: FoldedAccount,
                    sharedPool: SyncQuotaSharedPool?, id: String, amounts: [SyncViewAccountAmounts] = []) {
            self.account = account.withoutAmounts()
            self.subProvider = subProvider
            self.sourceLabel = sourceLabel
            self.plan = plan
            self.freshness = freshness
            self.headline = headline
            self.groups = groups
            self.foldedAccount = foldedAccount.withoutAmounts()
            self.sharedPool = sharedPool
            self.id = id
            self.amounts = amounts
        }

        /// The first instant after `now` when the displayed amount data may change.
        public func nextAmountChange(after now: Date) -> Date? {
            var next: Date?
            func consider(_ date: Date?) {
                guard let date, date > now, next.map({ date < $0 }) ?? true else { return }
                next = date
            }
            func considerAmount(observedAt: Date, endsAt: Date?, fetchedAt: Date?) {
                // The age bounds are inclusive; expiry occurs immediately after them.
                for age: TimeInterval in [86_400, 30 * 86_400] {
                    let boundary = observedAt.timeIntervalSinceReferenceDate + age
                    consider(Date(timeIntervalSinceReferenceDate: boundary.nextUp))
                }
                if let fetchedAt {
                    let boundary = fetchedAt.timeIntervalSinceReferenceDate + 30 * 86_400
                    consider(Date(timeIntervalSinceReferenceDate: boundary.nextUp))
                }
                consider(endsAt)
            }
            for row in rows {
                if let money = row.bucket.money {
                    considerAmount(observedAt: money.observedAt, endsAt: money.endsAt,
                                       fetchedAt: money.readingFetchedAt ?? account.fetchedAt)
                }
                for estimate in row.bucket.windowEstimates {
                    considerAmount(observedAt: estimate.observedAt, endsAt: estimate.endsAt,
                                       fetchedAt: estimate.readingFetchedAt ?? account.fetchedAt)
                }
            }
            for reading in amounts {
                for wallet in reading.wallets {
                    if let balance = wallet.balance {
                        considerAmount(observedAt: balance.observedAt, endsAt: balance.endsAt,
                                       fetchedAt: balance.readingFetchedAt ?? reading.readingFetchedAt)
                        for grant in balance.value.grants ?? [] {
                            consider(grant.startsAt.map { Date(timeIntervalSince1970: TimeInterval($0)) })
                            consider(grant.expiresAt.map { Date(timeIntervalSince1970: TimeInterval($0)) })
                        }
                    }
                    if let spend = wallet.spend {
                        considerAmount(observedAt: spend.observedAt, endsAt: spend.endsAt,
                                       fetchedAt: spend.readingFetchedAt ?? reading.readingFetchedAt)
                    }
                }
                if let inventory = reading.resetCredits {
                    considerAmount(observedAt: inventory.observedAt, endsAt: inventory.endsAt,
                                       fetchedAt: inventory.readingFetchedAt ?? reading.readingFetchedAt)
                    for credit in inventory.value.credits ?? [] { consider(credit.expiresAt) }
                }
            }
            return next
        }

        /// Matches any original account ID, including a pool reference to a folded copy.
        public func matchesAccountID(_ accountID: String) -> Bool {
            foldedAccount.allAccountIDs.contains { SyncJSONKey($0) == SyncJSONKey(accountID) }
        }

        /// The original reading and bucket eligible to use account-specific forecast lanes.
        public func forecastInput(forBucketID bucketID: String)
            -> (account: SyncViewQuotaAccount, bucket: SyncViewQuotaBucket)? {
            let key = SyncJSONKey(bucketID)
            guard rows.contains(where: { SyncJSONKey($0.bucket.id) == key }),
                  let bucket = foldedAccount.identityReading.buckets.first(where: { SyncJSONKey($0.id) == key }) else { return nil }
            return (foldedAccount.identityReading, bucket)
        }

        /// Forecast with the matching identity's own reading and lanes. If that reading
        /// cannot forecast, fall back to a cold start using just the displayed bucket.
        public func forecast(forBucketID bucketID: String, lanes: SyncViewQuotaForecastLanes,
                             activity: QuotaActivityContext = .empty, now: Date,
                             allowsPostResetGrace: Bool = false) -> SyncViewQuotaForecast? {
            let key = SyncJSONKey(bucketID)
            guard let displayed = rows.first(where: { SyncJSONKey($0.bucket.id) == key })?.bucket else { return nil }
            func coldStart(_ bucket: SyncViewQuotaBucket) -> SyncViewQuotaForecast {
                SyncViewerPayloads.quotaForecast(account: account, bucket: bucket, lanes: .empty, activity: activity,
                                                now: now, allowsPostResetGrace: allowsPostResetGrace)
            }
            // A displayed window that has not started has no forecast, whatever
            // an older identity reading still says about the previous window.
            if displayed.notStarted { return coldStart(displayed).withoutPrediction() }
            if foldedAccount.identityReading.isDeviceLocal {
                // The newest reading supplies the quota value. A shared pool's
                // percentFrom adjustment is display-only on this path.
                let bucket = foldedAccount.account.buckets.first { SyncJSONKey($0.id) == key } ?? displayed
                return coldStart(bucket)
            }
            guard let input = forecastInput(forBucketID: bucketID) else { return coldStart(displayed) }
            let differentWindow = input.bucket.resetAt.flatMap { reset in
                displayed.resetAt.map { abs(reset.timeIntervalSince($0)) > SyncQuotaLayout.resetAgreement }
            } ?? false
            // The identity forecast uses its original percentage even when
            // a shared pool draws a finer percentage via percentFrom.
            if differentWindow {
                let fallback = coldStart(displayed)
                if fallback.forecast != nil { return fallback }
            }
            let result = SyncViewerPayloads.quotaForecast(account: input.account, bucket: input.bucket, lanes: lanes,
                                                         activity: activity, now: now,
                                                         allowsPostResetGrace: allowsPostResetGrace)
            if differentWindow { return result.withoutPrediction() }
            if result.forecast != nil { return result }

            // The existing fallback uses the rendered bucket, including any pool adjustment.
            let fallback = coldStart(displayed)
            return fallback.forecast != nil ? fallback : result
        }
        /// Copies from other devices included in the display fold.
        public var collapsedCopies: Int { foldedAccount.readings.count - 1 }
        public let id: String

        /// Every row in drawing order.
        public var rows: [Row] { headline + groups.flatMap(\.rows) }
    }

    public struct Company: Sendable, Equatable, Identifiable {
        /// The company's key: its core representative (`.codex` for OpenAI),
        /// or the misc provider itself.
        public let representative: ToolType
        /// L1 company name ("OpenAI", "Anthropic").
        public let name: String
        /// One plan badge for the whole card, set when the Mac promotes one:
        /// the OpenAI card whose sources agree on the plan
        /// (`ProviderPlanDisplay.chatGPTQuotaBadge`, as `OpenAICombinedQuotaCard`
        /// draws it). Its members then carry no `plan`.
        public let plan: String?
        public let members: [Member]
        public var id: String { representative.rawValue }
    }

    public let primary: [Company]
    public let misc: [Company]
    public let notVisibleOnMac: [Company]
    public let notUpdatedRecently: [Company]
    /// What the layout was arranged by; empty fields mean the Mac's defaults.
    public let presentation: SyncQuotaPresentation
    /// The device whose presentation was used, nil when none was published.
    public let presentationDevice: String?

    /// The figure every bar should show: the publisher's choice, else the
    /// Mac's default (remaining).
    public var displayMode: DisplayMode { presentation.displayMode ?? .remaining }

    public func companies(in section: Section) -> [Company] {
        switch section {
        case .primary: primary
        case .misc: misc
        case .notVisibleOnMac: notVisibleOnMac
        case .notUpdatedRecently: notUpdatedRecently
        }
    }

    /// Resolves a saved limit ID through its current fold and only returns a row
    /// that survived filtering and shared-pool layout.
    public func resolveLimitID(_ savedID: String) -> String? {
        for section in Section.allCases {
            for company in companies(in: section) {
                for member in company.members {
                    if let id = member.foldedAccount.resolveLimitID(savedID),
                       member.rows.contains(where: { SyncJSONKey($0.id) == SyncJSONKey(id) }) { return id }
                }
            }
        }
        return nil
    }

    /// How long a visible account's last reading may be before it moves to
    /// `notUpdatedRecently`.
    public static let defaultRecentWindow: TimeInterval = 86_400

    public static func make(_ quota: SyncViewQuota, now: Date,
                            recentWindow: TimeInterval = defaultRecentWindow) -> SyncQuotaLayout {
        make(foldedAccounts: folded(quota), presentation: quota.presentation, presentationDevice: quota.presentationDevice,
             sharedPools: quota.sharedPools, now: now, recentWindow: recentWindow)
    }

    /// - Parameters:
    ///   - sharedPools: the Macs' shared-pool decisions, most authoritative
    ///     first (`SyncViewQuota.sharedPools`); see `pooled`.
    ///   - recentWindow: the age past which a visible account moves to
    ///     `notUpdatedRecently`.
    public static func make(accounts: [SyncViewQuotaAccount], presentation: SyncQuotaPresentation?,
                            presentationDevice: String? = nil, sharedPools: [SyncQuotaSharedPool] = [], now: Date,
                            recentWindow: TimeInterval = defaultRecentWindow,
                            annotatingDevices: Set<String> = [],
                            readingDevicesByAccountID: [String: Set<String>] = [:]) -> SyncQuotaLayout {
        make(foldedAccounts: folded(accounts, annotatingDevices: annotatingDevices,
                                    readingDevicesByAccountID: readingDevicesByAccountID), presentation: presentation,
             presentationDevice: presentationDevice, sharedPools: sharedPools, now: now, recentWindow: recentWindow)
    }

    /// Arranges rows that were folded before caller-side visibility or retirement filtering.
    public static func make(foldedAccounts: [FoldedAccount], presentation: SyncQuotaPresentation?,
                            presentationDevice: String? = nil, sharedPools: [SyncQuotaSharedPool] = [], now: Date,
                            recentWindow: TimeInterval = defaultRecentWindow) -> SyncQuotaLayout {
        let presentation = presentation ?? SyncQuotaPresentation()
        let foldedAccounts = foldedAccounts.filter { !RetiredQuotaProviders.contains($0.account.tool) }
        let byID = Dictionary(foldedAccounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var survivor: [String: String] = [:]
        for row in foldedAccounts where row.readings.count > 1 {
            for reading in row.readings {
                // A retained tag can still refer to a superseded device's reading.
                if reading.id != row.id || reading.device != row.account.device {
                    survivor[reading.id] = row.id
                }
            }
        }
        let amountAccounts = Set(foldedAccounts.filter { $0.readings.contains(where: \.hasAmounts) }.map(\.id))
        let (pooledAccounts, pools) = pooled(foldedAccounts.map(\.account), sharedPools, survivor: survivor,
                                             amountAccounts: amountAccounts)
        let staleAfter = TimeInterval(presentation.resolvedStaleAfterSeconds)
        let coreRank = Dictionary(uniqueKeysWithValues: presentation.resolvedCoreOrder.enumerated().map { ($1, $0) })
        let miscRank = Dictionary(uniqueKeysWithValues: presentation.resolvedMiscOrder.enumerated().map { ($1, $0) })

        var placed: [Section: [ToolType: [MemberProjection]]] = [:]
        for account in pooledAccounts where account.tool.isQuotaProvider {
            guard let fold = byID[account.id] else { continue }
            let tool = account.tool
            let company: ToolType
            let visible: Bool
            if let representative = tool.coreProviderRepresentative {
                company = representative
                visible = (presentation.isCoreVisible(tool) ?? true) && !presentation.isHiddenOnItsOwn(tool)
            } else if tool.isMiscPageProvider {
                company = tool
                visible = (presentation.isMiscVisible(tool) ?? true) && !presentation.isHiddenOnItsOwn(tool)
            } else { continue }
            let recent = now.timeIntervalSince(account.fetchedAt) <= recentWindow
            let section: Section = !visible ? .notVisibleOnMac
                : !recent ? .notUpdatedRecently
                : tool.isMiscPageProvider ? .misc : .primary
            if let projection = memberProjection(account, fold: fold, presentation: presentation, now: now) {
                placed[section, default: [:]][company, default: []].append(projection)
            }
        }

        func companies(_ section: Section) -> [Company] {
            let groups = placed[section] ?? [:]
            // Core companies in the Overview order, then misc providers in
            // the Misc page order.
            let keys = groups.keys.sorted { left, right in
                let l = coreRank[left].map { (0, $0) } ?? (1, miscRank[left] ?? Int.max)
                let r = coreRank[right].map { (0, $0) } ?? (1, miscRank[right] ?? Int.max)
                return l != r ? l < r : left.rawValue < right.rawValue
            }
            return keys.compactMap { key in
                let entries = groups[key]!.sorted { left, right in
                    let members = key.coreProviderMembers
                    let l = members.firstIndex(of: left.account.tool) ?? members.count
                    let r = members.firstIndex(of: right.account.tool) ?? members.count
                    return l != r ? l < r : left.account.account < right.account.account
                }
                let bothOpenAISources = Set(entries.map(\.account.tool)).isSuperset(of: [.codex, .chatgptChat])
                // The OpenAI card promotes one badge when every source agrees.
                let commonPlan = key == .codex
                    ? ProviderPlanDisplay.chatGPTQuotaBadge(sources: entries.map { ($0.account.plan, $0.account.displayPlan) })
                    : nil
                let members = entries.flatMap {
                    members(for: $0, labelsSource: bothOpenAISources,
                            showsPlan: commonPlan == nil, pool: pools[$0.account.id],
                            staleAfter: staleAfter, now: now)
                }
                guard !members.isEmpty else { return nil }
                return Company(representative: key, name: key.vendorName, plan: commonPlan, members: members)
            }
        }

        return SyncQuotaLayout(primary: companies(.primary), misc: companies(.misc),
                               notVisibleOnMac: companies(.notVisibleOnMac),
                               notUpdatedRecently: companies(.notUpdatedRecently),
                               presentation: presentation, presentationDevice: presentationDevice)
    }

    // MARK: Members

    private struct MemberProjection {
        let account: SyncViewQuotaAccount
        let fold: FoldedAccount
        let buckets: [SyncViewQuotaBucket]
        let amounts: [SyncViewAccountAmounts]
    }

    private static func memberProjection(_ account: SyncViewQuotaAccount, fold: FoldedAccount,
                                         presentation: SyncQuotaPresentation, now: Date) -> MemberProjection? {
        let provider = SyncJSONKey(account.tool.rawValue)
        var bucketIDs = Set<SyncJSONKey>()
        var groupTitles = Set<SyncJSONKey>()
        for rule in presentation.hiddenBuckets ?? [] where SyncJSONKey(rule.provider) == provider {
            switch rule.target {
            case let .bucket(id): bucketIDs.insert(SyncJSONKey(id))
            case let .group(title): groupTitles.insert(SyncJSONKey(title))
            }
        }
        func isHidden(_ bucketID: String, _ groupTitle: String?) -> Bool {
            bucketIDs.contains(SyncJSONKey(bucketID)) || (groupTitle.map { groupTitles.contains(SyncJSONKey($0)) } ?? false)
        }
        let hiddenAmounts = (presentation.hiddenAmounts ?? []).filter { SyncJSONKey($0.provider) == provider }.map(\.amountClass)
        let hiddenProvider = presentation.isHiddenOnItsOwn(account.tool)
        let amounts = hiddenProvider ? [] : fold.readings.compactMap { reading in
            visibleAmounts(reading, hidden: hiddenAmounts, isHidden: isHidden, now: now)
        }
        let omitBucketAmounts = hiddenProvider || now > account.fetchedAt.addingTimeInterval(30 * 86_400)
        let buckets = account.buckets.filter { !isHidden($0.id, $0.groupTitle) }.map { bucket in
            let money = omitBucketAmounts || hiddenAmounts.contains(.extraUsage) ? nil
                : bucket.money.flatMap { $0.isUsable(at: now) ? $0 : nil }
            let estimates = omitBucketAmounts ? [] : bucket.windowEstimates.filter { $0.isUsable(at: now) }
            return bucket.with(money: money, windowEstimates: estimates)
        }
        let originallyEmpty = fold.account.buckets.isEmpty && !fold.readings.contains(where: \.hasAmounts)
        guard originallyEmpty || !buckets.isEmpty || !amounts.isEmpty else { return nil }
        return MemberProjection(account: account, fold: fold, buckets: buckets, amounts: amounts)
    }

    /// Split visible buckets into the account's own row and any other SubProvider rows.
    private static func members(for projection: MemberProjection, labelsSource: Bool, showsPlan: Bool,
                                pool: PoolRole?, staleAfter: TimeInterval, now: Date) -> [Member] {
        let account = projection.account
        let fold = projection.fold
        let buckets = projection.buckets
        let amounts = projection.amounts
        let freshness = freshness(account, staleAfter: staleAfter, now: now)
        let subProvider = pool?.name
            ?? (account.tool.isChatGPTQuotaSource ? ToolType.chatGPTQuotaTitle : account.tool.quotaSubProviderName())
        let plan = showsPlan ? (account.displayPlan ?? pool?.planFallback) : nil
        let source: String? = labelsSource && account.tool.isChatGPTQuotaSource
            ? (account.tool == .chatgptChat ? "chatgpt.com" : ToolType.codex.toolName) : nil
        func member(_ buckets: [SyncViewQuotaBucket], subProvider: String, suppressGroups: Bool, id: String) -> Member {
            let split = QuotaBucketGroups.split(buckets, groupTitle: { suppressGroups ? nil : $0.groupTitle },
                                                title: QuotaGroupLabelLocalizer.display)
            func row(_ bucket: SyncViewQuotaBucket, group: String?) -> Row {
                let title = QuotaGroupLabelLocalizer.displayComposed(bucket.title)
                let composed = [subProvider, group ?? "", title].filter { !$0.isEmpty }.joined(separator: " · ")
                let short = [subProvider, QuotaGroupLabelLocalizer.displayComposed(bucket.shortLabel)]
                    .filter { !$0.isEmpty }.joined(separator: " ")
                return Row(tool: account.tool, bucket: bucket, title: title, groupTitle: group, subProvider: subProvider,
                           composedTitle: composed, shortTitle: short,
                           id: account.tool.rawValue + "/" + account.account + "/" + bucket.id,
                           money: bucket.money.flatMap { $0.isCurrent(at: now) ? $0 : nil },
                           windowEstimate: bucket.chosenWindowEstimate(at: now))
            }
            return Member(account: account, subProvider: subProvider, sourceLabel: source, plan: plan,
                          freshness: freshness, headline: split.primary.map { row($0, group: nil) },
                          groups: split.groups.map { group in
                              Group(title: group.title, rows: group.items.map { row($0, group: group.title) })
                          }, foldedAccount: fold, sharedPool: pool?.decision, id: id,
                          amounts: SyncJSONKey(id) == SyncJSONKey(account.id) ? amounts : [])
        }
        if pool != nil {
            return [member(buckets, subProvider: subProvider, suppressGroups: true, id: account.id)]
        }
        // A bucket the catalogue resolves to another SubProvider than the
        // tool's own (Cursor's `grok_bot_weekly` → Grok Bot) is that
        // SubProvider's row, named and grouped as the resolved identity says.
        let own = ProviderCatalog.quotaIdentity(tool: account.tool, bucketID: nil)?.subProvider.id
        var scoped: [(identity: QuotaIdentity, buckets: [SyncViewQuotaBucket])] = []
        var rest: [SyncViewQuotaBucket] = []
        for bucket in buckets {
            guard let identity = ProviderCatalog.quotaIdentity(tool: account.tool, bucketID: bucket.id),
                  identity.subProvider.id != own else {
                rest.append(bucket); continue
            }
            if let index = scoped.firstIndex(where: { $0.identity.subProvider.id == identity.subProvider.id }) {
                scoped[index].buckets.append(bucket)
            } else {
                scoped.append((identity, [bucket]))
            }
        }
        guard !scoped.isEmpty else {
            return [member(buckets, subProvider: subProvider, suppressGroups: false, id: account.id)]
        }
        var result: [Member] = []
        if !rest.isEmpty || !amounts.isEmpty {
            result.append(member(rest, subProvider: subProvider, suppressGroups: false, id: account.id))
        }
        for (identity, buckets) in scoped {
            result.append(member(buckets, subProvider: identity.subProviderName,
                                 suppressGroups: identity.grouping == .ungrouped,
                                 id: account.id + "/" + buckets[0].id))
        }
        return result
    }

    private static func visibleAmounts(_ reading: SyncViewQuotaAccount, hidden: [SyncQuotaHiddenAmountClass],
                                       isHidden: (String, String?) -> Bool, now: Date) -> SyncViewAccountAmounts? {
        guard now <= reading.fetchedAt.addingTimeInterval(30 * 86_400) else { return nil }
        let (selectedWallets, inventory) = reading.amountCandidates?.selected(at: now) ?? (reading.wallets, reading.resetCredits)
        let wallets = selectedWallets.compactMap { wallet -> SyncViewQuotaWallet? in
            let kind: SyncQuotaHiddenAmountClass = wallet.walletClass == .api ? .apiCredits : .subscriptionCredits
            guard !hidden.contains(kind) else { return nil }
            let balance = wallet.balance.flatMap { $0.isUsable(at: now) ? $0 : nil }
            let spend = wallet.spend.flatMap { $0.isUsable(at: now) ? $0 : nil }
            guard balance != nil || spend != nil else { return nil }
            return .init(walletClass: wallet.walletClass, unit: wallet.unit, balance: balance, spend: spend)
        }
        let resetCredits = inventory.flatMap { inventory -> SyncViewAmount<SyncViewResetCredits>? in
            guard !hidden.contains(.resetCredits), inventory.isUsable(at: now) else { return nil }
            let credits = inventory.value.credits?.filter { $0.expiresAt > now }.map { credit in
                SyncViewResetCredits.Credit(expiresAt: credit.expiresAt,
                                           clears: credit.clears?.filter { !isHidden($0.id, $0.groupTitle) })
            }
            let expired = (inventory.value.credits?.count ?? 0) - (credits?.count ?? 0)
            return inventory.replacingValue(.init(available: max(0, max(0, inventory.value.available) - Int64(expired)), credits: credits))
        }
        var amounts = SyncViewAccountAmounts(device: reading.device, wallets: wallets, resetCredits: resetCredits)
        amounts.readingFetchedAt = reading.fetchedAt
        return amounts.isEmpty ? nil : amounts
    }

    // MARK: Shared pools

    /// What a pool's stand-in account draws beside its row.
    struct PoolRole: Equatable {
        /// The product row's name, nil for the account's own SubProvider.
        let name: String?
        /// The badge when the stand-in account has none: the account the
        /// Mac reads the pool's percentage from (`percentFrom`).
        let planFallback: String?
        let decision: SyncQuotaSharedPool
    }

    /// The accounts with each Mac's shared-pool decision applied, in rank
    /// order: the stand-in account keeps the pool's row alone (with the
    /// finer percentage when the Mac draws one), and the members — rows, or
    /// whole accounts — are not drawn. Applied after duplicates fold
    /// (`folded`), which decides on the accounts as published: every account
    /// a decision names is first resolved through `survivor` to the copy that
    /// stayed, so a decision over a folded-away copy acts on — and keys its
    /// role by — the surviving one.
    ///
    /// A decision bound to a device (`SyncQuotaSharedPool.publisher`) only
    /// ever touches readings that device published, so one Mac's older
    /// decision can never hide or re-percent another Mac's newer reading:
    /// - when the reading chosen for any member or `percentFrom` account came
    ///   from another device, the decision is skipped;
    /// - when the reading chosen for its row came from another device, the
    ///   decision hides its own members only, and only when that other
    ///   device's decision already drew the same row (two Macs reading one
    ///   portable Grok account, each beside its own device-local Cursor);
    ///   otherwise it is skipped.
    ///
    /// A decision is also skipped when its row is not among `accounts`, or
    /// when an account it names was already claimed by a decision ranked
    /// before it.
    ///
    /// The device rules apply to the resolved account: when a decision names
    /// a copy that folded into another device's reading, that reading is not
    /// its own, so the decision neither re-percents nor trims it. Such a
    /// member is left to the surviving copy's own device instead of skipping
    /// the decision — but only when that device's decision names the same
    /// row and the same member, so its second pass hides the member once this
    /// decision drew the row; otherwise the decision is skipped as above.
    static func pooled(_ accounts: [SyncViewQuotaAccount], _ pools: [SyncQuotaSharedPool],
                       survivor: [String: String] = [:], amountAccounts: Set<String> = [])
        -> ([SyncViewQuotaAccount], [String: PoolRole]) {
        func resolve(_ id: String) -> String { survivor[id] ?? id }
        let original = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var byID = original
        var removed: Set<String> = []
        var claimed: Set<String> = []
        var roles: [String: PoolRole] = [:]
        // The rows drawn for a pool: stand-in account id → its bucket and the
        // device whose decision drew it.
        var drawn: [String: (bucket: SyncJSONKey, publisher: String?)] = [:]

        func isOwn(_ accountID: String, _ pool: SyncQuotaSharedPool) -> Bool {
            guard let publisher = pool.publisher, let account = original[accountID] else { return true }
            return account.device == publisher
        }
        func hideMembers(_ members: [SyncQuotaSharedPool.Row]) {
            for member in members {
                guard let account = byID[resolve(member.accountID)] else { continue }
                let rest = member.bucketKey.map { id in account.buckets.filter { SyncJSONKey($0.id) != id } } ?? []
                if rest.isEmpty, !account.hasAmounts, !amountAccounts.contains(account.id) {
                    removed.insert(account.id)
                } else {
                    byID[account.id] = account.with(buckets: rest)
                }
            }
        }

        // A member that folded into another device's reading which that
        // device's own decision on the same row hides in its second pass.
        func leftToSurvivor(_ member: SyncQuotaSharedPool.Row, of pool: SyncQuotaSharedPool, rowID: String) -> Bool {
            guard survivor[member.accountID] != nil else { return false }
            let id = resolve(member.accountID)
            guard !isOwn(id, pool), let device = original[id]?.device else { return false }
            return pools.contains { other in
                other.publisher == device && resolve(other.row.accountID) == rowID && other.row.bucketKey == pool.row.bucketKey
                    && other.members.contains { resolve($0.accountID) == id && $0.bucketKey == member.bucketKey }
            }
        }

        var membersOnly: [SyncQuotaSharedPool] = []
        for pool in pools {
            let rowID = resolve(pool.row.accountID)
            // Only a decision that draws its row may leave a member to another
            // device; one that hides members only must own every one of them.
            let ownMembers = isOwn(rowID, pool)
                ? pool.members.filter { !leftToSurvivor($0, of: pool, rowID: rowID) } : pool.members
            let others = Set((ownMembers.map(\.accountID) + [pool.percentFrom?.accountID].compactMap { $0 })
                .map(resolve)).subtracting([rowID])
            guard others.allSatisfy({ isOwn($0, pool) }) else { continue }
            guard isOwn(rowID, pool) else { membersOnly.append(pool); continue }
            let named = others.union([rowID])
            guard claimed.isDisjoint(with: named), let stand = byID[rowID],
                  var bucket = stand.buckets.first(where: { SyncJSONKey($0.id) == pool.row.bucketKey }) else { continue }
            claimed.formUnion(named)
            var fallback: String?
            if let from = pool.percentFrom, let source = byID[resolve(from.accountID)] {
                fallback = source.displayPlan
                if let finer = source.buckets.first(where: { SyncJSONKey($0.id) == from.bucketKey }), let used = finer.usedPercent {
                    bucket = bucket.with(usedPercent: used)
                }
            }
            hideMembers(ownMembers)
            byID[stand.id] = stand.with(buckets: [bucket])
            roles[stand.id] = PoolRole(name: pool.name, planFallback: fallback, decision: pool)
            drawn[stand.id] = (SyncJSONKey(bucket.id), pool.publisher)
        }
        // Decisions whose row another device's reading stands for: each hides
        // its own members once that device's decision drew the same row.
        for pool in membersOnly {
            guard let stand = original[resolve(pool.row.accountID)], let row = drawn[stand.id],
                  row.bucket == pool.row.bucketKey, row.publisher == stand.device else { continue }
            let members = Set(pool.members.map { resolve($0.accountID) })
            guard claimed.isDisjoint(with: members) else { continue }
            claimed.formUnion(members)
            hideMembers(pool.members)
        }
        return (accounts.compactMap { removed.contains($0.id) ? nil : byID[$0.id] }, roles)
    }

    private static func freshness(_ account: SyncViewQuotaAccount, staleAfter: TimeInterval, now: Date) -> Freshness {
        switch account.state {
        case .needsSignIn: return .needsSignIn
        case .refreshFailed: return .refreshFailed
        case .stale: return .stale
        case .ok, nil:
            return now.timeIntervalSince(account.fetchedAt) >= staleAfter ? .stale : .current
        }
    }

    // MARK: Display folding

    public struct FoldedAccount: Sendable, Equatable, Identifiable {
        /// The newest reading under the current display identity. Use this for drawing.
        public let account: SyncViewQuotaAccount
        /// Original device readings, newest first, with their own tags, devices and times.
        public let readings: [SyncViewQuotaAccount]
        /// The original reading with the display tag. Use its own buckets and observation
        /// time for account-level data such as forecasts.
        public let identityReading: SyncViewQuotaAccount
        public var id: String { account.id }
        public var allAccountIDs: Set<String> { Set(readings.map(\.id)) }

        /// Maps a saved limit ID under any current group member to its displayed row ID.
        public func resolveLimitID(_ savedID: String) -> String? {
            let accountIDs = allAccountIDs
            let key = SyncJSONKey(savedID)
            for bucket in account.buckets {
                let suffix = "/" + bucket.id
                if accountIDs.contains(where: { SyncJSONKey($0 + suffix) == key }) { return id + suffix }
            }
            return nil
        }

        /// Filters display buckets while keeping every original reading and its identity.
        public func withDisplayedBuckets(_ buckets: [SyncViewQuotaBucket]) -> Self {
            Self(display: account.with(buckets: buckets), readings: readings, identityReading: identityReading)
        }

        fileprivate func withoutAmounts() -> Self {
            Self(display: account.withoutAmounts(), readings: readings.map { $0.withoutAmounts() },
                 identityReading: identityReading.withoutAmounts())
        }

        fileprivate init(display: SyncViewQuotaAccount, readings: [SyncViewQuotaAccount],
                         identityReading: SyncViewQuotaAccount) {
            self.account = display.withDisplayIdentity(from: identityReading)
            self.readings = readings
            self.identityReading = identityReading
        }
    }

    /// Compatibility projection ordered by account ID, observation time, and device,
    /// like `folded(_:annotatingDevices:readingDevicesByAccountID:)`.
    public static func collapsed(_ accounts: [SyncViewQuotaAccount]) -> [(account: SyncViewQuotaAccount, copies: Int)] {
        folded(accounts).map { ($0.account, $0.readings.count - 1) }
    }

    public static func folded(_ quota: SyncViewQuota) -> [FoldedAccount] {
        folded(quota.accounts, annotatingDevices: quota.annotatingDevices,
               readingDevicesByAccountID: quota.readingDevicesByAccountID)
    }

    /// Groups display copies by tool, plan and bucket IDs. Each connected set of
    /// corroborating readings must agree pairwise and have disjoint reader devices.
    /// Returns rows in account ID order. A single portable tag takes precedence
    /// over local tags; otherwise the smallest local tag is used.
    public static func folded(_ accounts: [SyncViewQuotaAccount], annotatingDevices: Set<String> = [],
                              readingDevicesByAccountID: [String: Set<String>] = [:]) -> [FoldedAccount] {
        struct Key: Hashable {
            let tool: ToolType
            let plan: String?
            let buckets: Set<String>
        }

        let idCounts = Dictionary(accounts.map { ($0.id, 1) }, uniquingKeysWith: +)
        let candidates = Dictionary(grouping: accounts.indices.filter {
            let reading = accounts[$0]
            return reading.isDeviceLocal || (annotatingDevices.contains(reading.device)
                && readingDevicesByAccountID[reading.id]?.contains(reading.device) == true)
        }) { index in
            let reading = accounts[index]
            return Key(tool: reading.tool, plan: reading.plan, buckets: Set(reading.buckets.map(\.id)))
        }

        var rows = accounts.map { Optional(FoldedAccount(display: $0, readings: [$0], identityReading: $0)) }
        for candidates in candidates.values where candidates.count > 1 {
            let indices = candidates.sorted {
                (accounts[$0].fetchedAt, accounts[$0].id) < (accounts[$1].fetchedAt, accounts[$1].id)
            }
            let buckets = indices.map { index in
                Dictionary(accounts[index].buckets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
            let readers = indices.map { index in
                let reading = accounts[index]
                return (readingDevicesByAccountID[reading.id] ?? []).union([reading.device])
            }
            var neighbors = Array(repeating: [Int](), count: indices.count)
            var uncertain = neighbors
            for left in indices.indices {
                let older = accounts[indices[left]]
                guard buckets[left].count == older.buckets.count else { continue }
                for right in indices.indices.dropFirst(left + 1) {
                    let newer = accounts[indices[right]]
                    guard buckets[right].count == newer.buckets.count else { continue }
                    switch compare(buckets[left], buckets[right], older: older.fetchedAt, newer: newer.fetchedAt) {
                    case .agrees:
                        neighbors[left].append(right)
                        neighbors[right].append(left)
                    case .indeterminate:
                        uncertain[left].append(right)
                        uncertain[right].append(left)
                    case .conflicts:
                        break
                    }
                }
            }

            var visited: Set<Int> = []
            for start in indices.indices where visited.insert(start).inserted {
                var component = [start]
                var next = 0
                while next < component.count {
                    for neighbor in neighbors[component[next]] where visited.insert(neighbor).inserted {
                        component.append(neighbor)
                    }
                    next += 1
                }
                guard component.count > 1,
                      component.allSatisfy({ neighbors[$0].count == component.count - 1 }) else { continue }
                let members = component.map { indices[$0] }
                let group = members.map { accounts[$0] }
                let portable = group.filter { !$0.isDeviceLocal }
                guard portable.count <= 1, group.allSatisfy({ idCounts[$0.id] == 1 }) else { continue }

                var devices: Set<String> = []
                guard component.allSatisfy({ index in
                    guard devices.isDisjoint(with: readers[index]) else { return false }
                    devices.formUnion(readers[index])
                    return true
                }) else { continue }

                // Any uncertain edge leaves the agreeing component. An outside
                // reading can still make the identity ambiguous.
                guard !component.contains(where: { member in
                    uncertain[member].contains { outside in
                        !devices.isDisjoint(with: readers[outside])
                            || (!portable.isEmpty && !accounts[indices[outside]].isDeviceLocal)
                    }
                }) else { continue }
                let readings = group.sorted {
                    $0.fetchedAt != $1.fetchedAt ? $0.fetchedAt > $1.fetchedAt : $0.device < $1.device
                }
                guard let display = readings.first,
                      let identity = portable.first ?? group.min(by: { $0.account < $1.account }) else { continue }
                for index in members { rows[index] = nil }
                rows[indices[start]] = FoldedAccount(display: display, readings: readings, identityReading: identity)
            }
        }
        return rows.compactMap { $0 }.sorted {
            ($0.id, $0.account.fetchedAt, $0.account.device) < ($1.id, $1.account.fetchedAt, $1.account.device)
        }
    }

    /// How far apart two comparable resets for the same bucket may be.
    public static let resetAgreement: TimeInterval = 60

    private enum Agreement {
        case agrees, conflicts, indeterminate
    }

    private static func compare(_ beforeBuckets: [String: SyncViewQuotaBucket],
                                _ afterBuckets: [String: SyncViewQuotaBucket], older: Date, newer: Date) -> Agreement {
        var agrees = false
        var uncertain = false
        for (id, before) in beforeBuckets {
            guard let after = afterBuckets[id] else { return .indeterminate }
            if before.hasRollingReset || after.hasRollingReset || before.notStarted || after.notStarted { continue }
            if let old = before.resetAt, let new = after.resetAt,
               old <= older, new <= older, abs(old.timeIntervalSince(new)) <= resetAgreement {
                agrees = true
                continue
            }
            if crossedWindow(before: before, after: after, older: older, newer: newer) { continue }
            switch (before.resetAt, after.resetAt) {
            case (nil, nil):
                continue
            case (let old?, let new?) where old > newer && new > newer:
                if abs(old.timeIntervalSince(new)) > resetAgreement { return .conflicts }
                agrees = true
            default:
                uncertain = true
            }
        }
        return agrees && !uncertain ? .agrees : .indeterminate
    }

    /// A window boundary can explain a changed reset without corroborating identity.
    /// Allow rounding at both ends of the observation interval and at the window seam.
    private static func crossedWindow(before: SyncViewQuotaBucket, after: SyncViewQuotaBucket,
                                      older: Date, newer: Date) -> Bool {
        let interval = older.addingTimeInterval(-resetAgreement)...newer.addingTimeInterval(resetAgreement)
        if let end = before.resetAt, !interval.contains(end) { return false }
        guard let reset = after.resetAt else { return before.resetAt != nil }
        // Either reading's length describes the bucket. With neither, a reset that
        // fell between the reads is skipped; with one, the new window is still checked.
        let known = after.windowSeconds ?? before.windowSeconds
        if let end = before.resetAt, known == nil, (older...newer).contains(end) { return true }
        guard let length = known, length > 0 else { return false }
        let start = reset.addingTimeInterval(-TimeInterval(length))
        guard interval.contains(start) else { return false }
        guard let end = before.resetAt else { return true }
        return reset > end && start.timeIntervalSince(end) >= -resetAgreement
    }
}
