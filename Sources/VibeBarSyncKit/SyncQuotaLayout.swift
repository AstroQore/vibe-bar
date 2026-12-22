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
        /// Copies of this account from other devices that were folded in
        /// (`SyncQuotaLayout.collapsed` keeps the newest of a per-device
        /// account when the copies are provably one subscription).
        public let collapsedCopies: Int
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

    /// How long a visible account's last reading may be before it moves to
    /// `notUpdatedRecently`.
    public static let defaultRecentWindow: TimeInterval = 86_400

    public static func make(_ quota: SyncViewQuota, now: Date,
                            recentWindow: TimeInterval = defaultRecentWindow) -> SyncQuotaLayout {
        make(accounts: quota.accounts, presentation: quota.presentation, presentationDevice: quota.presentationDevice,
             sharedPools: quota.sharedPools, now: now, recentWindow: recentWindow)
    }

    /// - Parameters:
    ///   - sharedPools: the Macs' shared-pool decisions, most authoritative
    ///     first (`SyncViewQuota.sharedPools`); see `pooled`.
    ///   - recentWindow: the age past which a visible account moves to
    ///     `notUpdatedRecently`.
    public static func make(accounts: [SyncViewQuotaAccount], presentation: SyncQuotaPresentation?,
                            presentationDevice: String? = nil, sharedPools: [SyncQuotaSharedPool] = [], now: Date,
                            recentWindow: TimeInterval = defaultRecentWindow) -> SyncQuotaLayout {
        let presentation = presentation ?? SyncQuotaPresentation()
        // Copies fold on the accounts as published, so a pool decision that
        // trims one copy never breaks the fold; the decisions then resolve
        // every account they name through `survivor` to the copy that stayed.
        let fold = folded(accounts)
        let copyCounts = Dictionary(fold.kept.map { ($0.account.id, $0.copies) }, uniquingKeysWith: { first, _ in first })
        let (pooledAccounts, pools) = pooled(fold.kept.map(\.account), sharedPools, survivor: fold.survivor)
        let staleAfter = TimeInterval(presentation.resolvedStaleAfterSeconds)
        let coreRank = Dictionary(uniqueKeysWithValues: presentation.resolvedCoreOrder.enumerated().map { ($1, $0) })
        let miscRank = Dictionary(uniqueKeysWithValues: presentation.resolvedMiscOrder.enumerated().map { ($1, $0) })

        var placed: [Section: [ToolType: [(account: SyncViewQuotaAccount, copies: Int)]]] = [:]
        for account in pooledAccounts where account.tool.isQuotaProvider {
            let copies = copyCounts[account.id] ?? 0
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
            placed[section, default: [:]][company, default: []].append((account, copies))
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
            return keys.map { key in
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
                return Company(representative: key, name: key.vendorName, plan: commonPlan, members: entries.flatMap {
                    members(for: $0.account, copies: $0.copies, labelsSource: bothOpenAISources,
                            showsPlan: commonPlan == nil, pool: pools[$0.account.id], staleAfter: staleAfter, now: now)
                })
            }
        }

        return SyncQuotaLayout(primary: companies(.primary), misc: companies(.misc),
                               notVisibleOnMac: companies(.notVisibleOnMac),
                               notUpdatedRecently: companies(.notUpdatedRecently),
                               presentation: presentation, presentationDevice: presentationDevice)
    }

    // MARK: Members

    /// One member per card row: a bucket the catalogue resolves to another
    /// SubProvider is that SubProvider's own row, as on the Mac — Cursor's
    /// `grok_bot_weekly` is Grok Bot's, its group title suppressed because the
    /// resolved grouping is `ungrouped`. An account
    /// that stands for a shared pool (`pool`) is one member, the pool's row
    /// alone, under the Mac's name for it.
    private static func members(for account: SyncViewQuotaAccount, copies: Int, labelsSource: Bool, showsPlan: Bool,
                                pool: PoolRole?, staleAfter: TimeInterval, now: Date) -> [Member] {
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
                           id: account.tool.rawValue + "/" + account.account + "/" + bucket.id)
            }
            return Member(account: account, subProvider: subProvider, sourceLabel: source, plan: plan,
                          freshness: freshness, headline: split.primary.map { row($0, group: nil) },
                          groups: split.groups.map { group in
                              Group(title: group.title, rows: group.items.map { row($0, group: group.title) })
                          }, collapsedCopies: copies, id: id)
        }
        if pool != nil {
            return [member(account.buckets, subProvider: subProvider, suppressGroups: true, id: account.id)]
        }
        // A bucket the catalogue resolves to another SubProvider than the
        // tool's own (Cursor's `grok_bot_weekly` → Grok Bot) is that
        // SubProvider's row, named and grouped as the resolved identity says.
        let own = ProviderCatalog.quotaIdentity(tool: account.tool, bucketID: nil)?.subProvider.id
        var scoped: [(identity: QuotaIdentity, buckets: [SyncViewQuotaBucket])] = []
        var rest: [SyncViewQuotaBucket] = []
        for bucket in account.buckets {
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
            return [member(account.buckets, subProvider: subProvider, suppressGroups: false, id: account.id)]
        }
        var result: [Member] = []
        if !rest.isEmpty { result.append(member(rest, subProvider: subProvider, suppressGroups: false, id: account.id)) }
        for (identity, buckets) in scoped {
            result.append(member(buckets, subProvider: identity.subProviderName,
                                 suppressGroups: identity.grouping == .ungrouped,
                                 id: account.id + "/" + buckets[0].id))
        }
        return result
    }

    // MARK: Shared pools

    /// What a pool's stand-in account draws beside its row.
    struct PoolRole: Equatable {
        /// The product row's name, nil for the account's own SubProvider.
        let name: String?
        /// The badge when the stand-in account has none: the account the
        /// Mac reads the pool's percentage from (`percentFrom`).
        let planFallback: String?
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
                       survivor: [String: String] = [:]) -> ([SyncViewQuotaAccount], [String: PoolRole]) {
        func resolve(_ id: String) -> String { survivor[id] ?? id }
        let original = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var byID = original
        var removed: Set<String> = []
        var claimed: Set<String> = []
        var roles: [String: PoolRole] = [:]
        // The rows drawn for a pool: stand-in account id → its bucket and the
        // device whose decision drew it.
        var drawn: [String: (bucket: String, publisher: String?)] = [:]

        func isOwn(_ accountID: String, _ pool: SyncQuotaSharedPool) -> Bool {
            guard let publisher = pool.publisher, let account = original[accountID] else { return true }
            return account.device == publisher
        }
        func hideMembers(_ members: [SyncQuotaSharedPool.Row]) {
            for member in members {
                guard let account = byID[resolve(member.accountID)] else { continue }
                guard let id = member.bucket else { removed.insert(account.id); continue }
                let rest = account.buckets.filter { $0.id != id }
                if rest.isEmpty { removed.insert(account.id) } else { byID[account.id] = account.with(buckets: rest) }
            }
        }

        // A member that folded into another device's reading which that
        // device's own decision on the same row hides in its second pass.
        func leftToSurvivor(_ member: SyncQuotaSharedPool.Row, of pool: SyncQuotaSharedPool, rowID: String) -> Bool {
            guard survivor[member.accountID] != nil else { return false }
            let id = resolve(member.accountID)
            guard !isOwn(id, pool), let device = original[id]?.device else { return false }
            return pools.contains { other in
                other.publisher == device && resolve(other.row.accountID) == rowID && other.row.bucket == pool.row.bucket
                    && other.members.contains { resolve($0.accountID) == id && $0.bucket == member.bucket }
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
                  var bucket = stand.buckets.first(where: { $0.id == pool.row.bucket }) else { continue }
            claimed.formUnion(named)
            var fallback: String?
            if let from = pool.percentFrom, let source = byID[resolve(from.accountID)] {
                fallback = source.displayPlan
                if let finer = source.buckets.first(where: { $0.id == from.bucket }), let used = finer.usedPercent {
                    bucket = SyncViewQuotaBucket(id: bucket.id, title: bucket.title, shortLabel: bucket.shortLabel,
                                                 groupTitle: bucket.groupTitle, usedPercent: used, resetAt: bucket.resetAt,
                                                 windowSeconds: bucket.windowSeconds, notStarted: bucket.notStarted,
                                                 hasRollingReset: bucket.hasRollingReset, shares: bucket.shares)
                }
            }
            hideMembers(ownMembers)
            byID[stand.id] = stand.with(buckets: [bucket])
            roles[stand.id] = PoolRole(name: pool.name, planFallback: fallback)
            drawn[stand.id] = (bucket.id, pool.publisher)
        }
        // Decisions whose row another device's reading stands for: each hides
        // its own members once that device's decision drew the same row.
        for pool in membersOnly {
            guard let stand = original[resolve(pool.row.accountID)], let row = drawn[stand.id],
                  row.bucket == pool.row.bucket, row.publisher == stand.device else { continue }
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

    // MARK: Duplicates

    /// Copies of one per-device account folded into the newest.
    ///
    /// An account with no portable identity gets a different tag on every
    /// device, so two Macs reading it publish two accounts. Folding is only
    /// ever done where the copies are provably one subscription; anything
    /// short of that stays separate, because showing a copy twice is
    /// recoverable and hiding a real account is not:
    /// - only accounts their publisher flagged `isDeviceLocal` are
    ///   candidates. An unflagged account — from a writer too old to flag,
    ///   or one whose tag is portable — is never folded;
    /// - candidates with the same tool, plan and set of bucket ids form a
    ///   group, which folds only when it spans more than one device and every
    ///   contributing device holds exactly one candidate in it (two
    ///   look-alike accounts on one device are distinct local accounts, and
    ///   which of them another device's copy matches cannot be known);
    /// - the readings must corroborate: at least one bucket id must carry a
    ///   reset time on every candidate, and every bucket id whose reset time
    ///   any candidate carries must carry one on every candidate, all within
    ///   `resetAgreement` of each other. With no comparable reset time the
    ///   group does not fold.
    ///
    /// The newest reading of a folded group stays (the lower device id breaks
    /// a tie) and counts the others in `copies`.
    public static func collapsed(_ accounts: [SyncViewQuotaAccount]) -> [(account: SyncViewQuotaAccount, copies: Int)] {
        folded(accounts).kept
    }

    /// `collapsed`, plus `survivor`: every folded-away account id mapped to
    /// the id of the copy that stayed in its place.
    static func folded(_ accounts: [SyncViewQuotaAccount])
        -> (kept: [(account: SyncViewQuotaAccount, copies: Int)], survivor: [String: String]) {
        struct Key: Hashable { let tool: ToolType; let plan: String; let buckets: [String] }
        var candidates: [Key: [SyncViewQuotaAccount]] = [:]
        for account in accounts where account.isDeviceLocal {
            let key = Key(tool: account.tool, plan: account.plan ?? "", buckets: account.buckets.map(\.id).sorted())
            candidates[key, default: []].append(account)
        }
        var dropped: Set<String> = []
        var copies: [String: Int] = [:]
        var survivor: [String: String] = [:]
        for group in candidates.values {
            let perDevice = Dictionary(grouping: group, by: \.device)
            guard perDevice.count > 1, perDevice.values.allSatisfy({ $0.count == 1 }), corroborate(group) else { continue }
            let newest = group.min {
                $0.fetchedAt != $1.fetchedAt ? $0.fetchedAt > $1.fetchedAt
                    : $0.device != $1.device ? $0.device < $1.device : $0.account < $1.account
            }!
            let folded = group.filter { $0.id != newest.id }
            dropped.formUnion(folded.map(\.id))
            for copy in folded { survivor[copy.id] = newest.id }
            copies[newest.id] = folded.count
        }
        return (accounts.filter { !dropped.contains($0.id) }.map { ($0, copies[$0.id] ?? 0) }, survivor)
    }

    /// How far apart two readings of one bucket's reset time may be and
    /// still be taken for the same subscription's window.
    public static let resetAgreement: TimeInterval = 60

    /// Whether every shared bucket with a reset time resets at the same
    /// moment, within `resetAgreement`, on every candidate — and at least one
    /// bucket does. Readings that carry no reset time at all prove nothing:
    /// two independent accounts on one plan look exactly alike, so they stay
    /// separate.
    private static func corroborate(_ group: [SyncViewQuotaAccount]) -> Bool {
        var resets: [String: [Date?]] = [:]
        for account in group {
            for bucket in account.buckets { resets[bucket.id, default: []].append(bucket.resetAt) }
        }
        var compared = false
        for values in resets.values where values.contains(where: { $0 != nil }) {
            let dates = values.compactMap { $0 }
            guard dates.count == values.count, values.count == group.count,
                  let earliest = dates.min(), let latest = dates.max(),
                  latest.timeIntervalSince(earliest) <= resetAgreement else { return false }
            compared = true
        }
        return compared
    }
}

private extension SyncViewQuotaAccount {
    func with(buckets: [SyncViewQuotaBucket]) -> SyncViewQuotaAccount {
        SyncViewQuotaAccount(tool: tool, account: account, plan: plan, fetchedAt: fetchedAt, buckets: buckets,
                             device: device, planLabel: planLabel, state: state, lastAttemptAt: lastAttemptAt,
                             isDeviceLocal: isDeviceLocal)
    }
}
