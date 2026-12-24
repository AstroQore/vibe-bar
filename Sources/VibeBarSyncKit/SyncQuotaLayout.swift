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
        /// The account as drawn. For a forecast use `foldedAccount.identityReading`.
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
        /// Display fold before any shared-pool presentation is applied.
        public let foldedAccount: FoldedAccount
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

    /// How long a visible account's last reading may be before it moves to
    /// `notUpdatedRecently`.
    public static let defaultRecentWindow: TimeInterval = 86_400

    public static func make(_ quota: SyncViewQuota, now: Date,
                            recentWindow: TimeInterval = defaultRecentWindow) -> SyncQuotaLayout {
        make(accounts: quota.accounts, presentation: quota.presentation, presentationDevice: quota.presentationDevice,
             sharedPools: quota.sharedPools, now: now, recentWindow: recentWindow,
             annotatingDevices: quota.annotatingDevices)
    }

    /// - Parameters:
    ///   - sharedPools: the Macs' shared-pool decisions, most authoritative
    ///     first (`SyncViewQuota.sharedPools`); see `pooled`.
    ///   - recentWindow: the age past which a visible account moves to
    ///     `notUpdatedRecently`.
    public static func make(accounts: [SyncViewQuotaAccount], presentation: SyncQuotaPresentation?,
                            presentationDevice: String? = nil, sharedPools: [SyncQuotaSharedPool] = [], now: Date,
                            recentWindow: TimeInterval = defaultRecentWindow,
                            annotatingDevices: Set<String> = []) -> SyncQuotaLayout {
        let presentation = presentation ?? SyncQuotaPresentation()
        // Copies fold on the accounts as published, so a pool decision that
        // trims one copy never breaks the fold; the decisions then resolve
        // every account they name through `survivor` to the copy that stayed.
        let foldedAccounts = folded(accounts, annotatingDevices: annotatingDevices)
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
        let (pooledAccounts, pools) = pooled(foldedAccounts.map(\.account), sharedPools, survivor: survivor)
        let staleAfter = TimeInterval(presentation.resolvedStaleAfterSeconds)
        let coreRank = Dictionary(uniqueKeysWithValues: presentation.resolvedCoreOrder.enumerated().map { ($1, $0) })
        let miscRank = Dictionary(uniqueKeysWithValues: presentation.resolvedMiscOrder.enumerated().map { ($1, $0) })

        var placed: [Section: [ToolType: [(account: SyncViewQuotaAccount, fold: FoldedAccount)]]] = [:]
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
            placed[section, default: [:]][company, default: []].append((account, fold))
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
                    members(for: $0.account, fold: $0.fold, labelsSource: bothOpenAISources,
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
    private static func members(for account: SyncViewQuotaAccount, fold: FoldedAccount, labelsSource: Bool, showsPlan: Bool,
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
                          }, foldedAccount: fold, id: id)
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
                    bucket = bucket.with(usedPercent: used)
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

    // MARK: Display folding

    public struct FoldedAccount: Sendable, Equatable, Identifiable {
        /// The newest reading under the stable display identity. Use this for drawing.
        public let account: SyncViewQuotaAccount
        /// Original device readings, newest first, with their own tags, devices and times.
        public let readings: [SyncViewQuotaAccount]
        /// The original reading with the display tag. Use its own buckets and observation
        /// time for account-level data such as forecasts.
        public let identityReading: SyncViewQuotaAccount
        public var id: String { account.id }

        fileprivate init(display: SyncViewQuotaAccount, readings: [SyncViewQuotaAccount],
                         identityReading: SyncViewQuotaAccount) {
            self.account = display.withDisplayIdentity(from: identityReading)
            self.readings = readings
            self.identityReading = identityReading
        }
    }

    /// Compatibility projection of the display rows and their extra copy counts.
    public static func collapsed(_ accounts: [SyncViewQuotaAccount]) -> [(account: SyncViewQuotaAccount, copies: Int)] {
        folded(accounts).map { ($0.account, $0.readings.count - 1) }
    }

    public static func folded(_ quota: SyncViewQuota) -> [FoldedAccount] {
        folded(quota.accounts, annotatingDevices: quota.annotatingDevices)
    }

    /// Groups display copies by tool, plan and bucket IDs, keeping each row at
    /// its first input position. Each pair in a group must corroborate, and
    /// each device and account ID may contribute only one reading. A single
    /// portable tag from an annotating device takes precedence over local tags.
    /// For an all-local group the lexicographically smallest tag is stable.
    public static func folded(_ accounts: [SyncViewQuotaAccount],
                              annotatingDevices: Set<String> = []) -> [FoldedAccount] {
        struct Key: Hashable {
            let tool: ToolType
            let plan: String?
            let buckets: Set<String>
        }

        let idCounts = Dictionary(accounts.map { ($0.id, 1) }, uniquingKeysWith: +)
        let candidates = Dictionary(grouping: accounts.indices.filter {
            accounts[$0].isDeviceLocal || annotatingDevices.contains(accounts[$0].device)
        }) { index in
            let reading = accounts[index]
            return Key(tool: reading.tool, plan: reading.plan, buckets: Set(reading.buckets.map(\.id)))
        }

        var rows = accounts.map { Optional(FoldedAccount(display: $0, readings: [$0], identityReading: $0)) }
        for indices in candidates.values where indices.count > 1 {
            let group = indices.map { accounts[$0] }
            let portable = group.filter { !$0.isDeviceLocal }
            guard portable.count <= 1,
                  Set(group.map(\.device)).count == group.count,
                  group.allSatisfy({ idCounts[$0.id] == 1 }),
                  corroborate(group) else { continue }

            let readings = group.sorted {
                $0.fetchedAt != $1.fetchedAt ? $0.fetchedAt > $1.fetchedAt : $0.device < $1.device
            }
            guard let display = readings.first, let first = indices.first,
                  let identity = portable.first ?? group.min(by: { $0.account < $1.account }) else { continue }
            for index in indices { rows[index] = nil }
            rows[first] = FoldedAccount(display: display, readings: readings, identityReading: identity)
        }
        return rows.compactMap { $0 }
    }

    /// How far apart two comparable resets for the same bucket may be.
    public static let resetAgreement: TimeInterval = 60

    private static func corroborate(_ group: [SyncViewQuotaAccount]) -> Bool {
        // Repeated bucket IDs are ambiguous. Index once for all pair checks.
        let buckets = group.map {
            Dictionary($0.buckets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        guard group.indices.allSatisfy({ buckets[$0].count == group[$0].buckets.count }) else { return false }

        for left in group.indices {
            for right in group.indices.dropFirst(left + 1) {
                let (older, newer) = group[left].fetchedAt <= group[right].fetchedAt ? (left, right) : (right, left)
                var compared = false
                for (id, before) in buckets[older] {
                    guard let after = buckets[newer][id] else { return false }
                    if before.hasRollingReset || after.hasRollingReset || before.notStarted || after.notStarted {
                        continue
                    }
                    switch (before.resetAt, after.resetAt) {
                    case (nil, nil):
                        continue
                    case (let old?, let new?) where abs(old.timeIntervalSince(new)) <= resetAgreement:
                        compared = true
                    default:
                        guard crossedWindow(before: before, after: after,
                                            older: group[older].fetchedAt, newer: group[newer].fetchedAt)
                        else { return false }
                    }
                }
                guard compared else { return false }
            }
        }
        return true
    }

    /// A window boundary explains a missing or changed reset, but contributes
    /// no agreement. Two dated windows must also be non-overlapping.
    private static func crossedWindow(before: SyncViewQuotaBucket, after: SyncViewQuotaBucket,
                                      older: Date, newer: Date) -> Bool {
        if let end = before.resetAt, !(older...newer).contains(end) { return false }
        guard let reset = after.resetAt else { return before.resetAt != nil }
        guard let length = after.windowSeconds, length > 0 else { return false }
        let start = reset.addingTimeInterval(-TimeInterval(length))
        return (older...newer).contains(start) && start >= (before.resetAt ?? older)
    }
}
