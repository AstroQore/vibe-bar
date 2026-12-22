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
/// - `notVisibleOnMac` — a company or provider the Mac's user turned off;
/// - `notUpdatedRecently` — visible, but last read longer ago than
///   `recentWindow`, so it should not stand for the account's current state.
///
/// One company can appear in two sections when its members differ (a fresh
/// Codex reading beside a months-old ChatGPT Chat one).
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
        /// OpenAI sources, "Grok Bot" for Cursor's Grok Bot pool, otherwise
        /// the tool's SubProvider.
        public let subProvider: String
        /// When one OpenAI card holds both sources, which one this is
        /// ("Codex" or "chatgpt.com"), as the Mac labels them; else nil.
        public let sourceLabel: String?
        /// The plan badge: the Mac's own when published, else the raw plan
        /// in the default format.
        public let plan: String?
        public let freshness: Freshness
        /// Rows with no group title, in the publisher's order.
        public let headline: [Row]
        /// Titled groups, in the order each first appears.
        public let groups: [Group]
        /// Copies of this account from other devices that were folded in
        /// (`SyncQuotaLayout` keeps the newest of a per-device account).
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
             annotatingDevices: quota.annotatingDevices, now: now, recentWindow: recentWindow)
    }

    /// - Parameters:
    ///   - annotatingDevices: devices whose writers flag per-device account
    ///     tags (`SyncViewQuota.annotatingDevices`); see `collapsed`.
    ///   - recentWindow: the age past which a visible account moves to
    ///     `notUpdatedRecently`.
    public static func make(accounts: [SyncViewQuotaAccount], presentation: SyncQuotaPresentation?,
                            presentationDevice: String? = nil, annotatingDevices: Set<String> = [], now: Date,
                            recentWindow: TimeInterval = defaultRecentWindow) -> SyncQuotaLayout {
        let presentation = presentation ?? SyncQuotaPresentation()
        let staleAfter = TimeInterval(presentation.resolvedStaleAfterSeconds)
        let coreRank = Dictionary(uniqueKeysWithValues: presentation.resolvedCoreOrder.enumerated().map { ($1, $0) })
        let miscRank = Dictionary(uniqueKeysWithValues: presentation.resolvedMiscOrder.enumerated().map { ($1, $0) })

        var placed: [Section: [ToolType: [(account: SyncViewQuotaAccount, copies: Int)]]] = [:]
        for (account, copies) in collapsed(accounts, annotatingDevices: annotatingDevices) where account.tool.isQuotaProvider {
            let tool = account.tool
            let company: ToolType
            let visible: Bool
            if let representative = tool.coreProviderRepresentative {
                company = representative
                visible = presentation.isCoreVisible(tool) ?? true
            } else if tool.isMiscPageProvider {
                company = tool
                visible = presentation.isMiscVisible(tool) ?? true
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
                return Company(representative: key, name: key.vendorName, members: entries.flatMap {
                    members(for: $0.account, copies: $0.copies, labelsSource: bothOpenAISources,
                            staleAfter: staleAfter, now: now)
                })
            }
        }

        return SyncQuotaLayout(primary: companies(.primary), misc: companies(.misc),
                               notVisibleOnMac: companies(.notVisibleOnMac),
                               notUpdatedRecently: companies(.notUpdatedRecently),
                               presentation: presentation, presentationDevice: presentationDevice)
    }

    // MARK: Members

    /// One member per card row: Cursor's Grok Bot pool is its own row, as on
    /// the Mac (`grok_bot_weekly`, its group title suppressed).
    private static func members(for account: SyncViewQuotaAccount, copies: Int, labelsSource: Bool,
                                staleAfter: TimeInterval, now: Date) -> [Member] {
        let freshness = freshness(account, staleAfter: staleAfter, now: now)
        let subProvider = account.tool.isChatGPTQuotaSource ? ToolType.chatGPTQuotaTitle : account.tool.quotaSubProviderName()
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
            return Member(account: account, subProvider: subProvider, sourceLabel: source, plan: account.displayPlan,
                          freshness: freshness, headline: split.primary.map { row($0, group: nil) },
                          groups: split.groups.map { group in
                              Group(title: group.title, rows: group.items.map { row($0, group: group.title) })
                          }, collapsedCopies: copies, id: id)
        }
        guard account.tool == .cursor, account.buckets.contains(where: { $0.id == grokBotBucket }) else {
            return [member(account.buckets, subProvider: subProvider, suppressGroups: false, id: account.id)]
        }
        let pool = account.buckets.filter { $0.id == grokBotBucket }
        let rest = account.buckets.filter { $0.id != grokBotBucket }
        var result: [Member] = []
        if !rest.isEmpty { result.append(member(rest, subProvider: subProvider, suppressGroups: false, id: account.id)) }
        result.append(member(pool, subProvider: account.tool.quotaSubProviderName(bucketID: grokBotBucket),
                             suppressGroups: true, id: account.id + "/" + grokBotBucket))
        return result
    }

    private static let grokBotBucket = "grok_bot_weekly"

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
    /// device, so two Macs reading it publish two accounts. Copies are
    /// recognised by the same tool, plan and set of bucket ids, published by
    /// different devices, each either flagged `isDeviceLocal` or from a
    /// device whose writer cannot flag (not in `annotatingDevices`). The
    /// newest reading stays (the lower device id breaks a tie). Accounts one
    /// device publishes are never folded together — they are distinct local
    /// accounts on that device — and an account a flagging writer did not
    /// flag has a portable identity, so it is never folded either.
    public static func collapsed(_ accounts: [SyncViewQuotaAccount],
                                 annotatingDevices: Set<String>) -> [(account: SyncViewQuotaAccount, copies: Int)] {
        struct Key: Hashable { let tool: ToolType; let plan: String; let buckets: [String] }
        func key(_ account: SyncViewQuotaAccount) -> Key {
            Key(tool: account.tool, plan: account.plan ?? "", buckets: account.buckets.map(\.id).sorted())
        }
        func foldable(_ account: SyncViewQuotaAccount) -> Bool {
            account.isDeviceLocal || !annotatingDevices.contains(account.device)
        }
        var candidates: [Key: [SyncViewQuotaAccount]] = [:]
        for account in accounts where foldable(account) { candidates[key(account), default: []].append(account) }
        var dropped: Set<String> = []
        var copies: [String: Int] = [:]
        for group in candidates.values where Set(group.map(\.device)).count > 1 {
            let newest = group.min {
                $0.fetchedAt != $1.fetchedAt ? $0.fetchedAt > $1.fetchedAt
                    : $0.device != $1.device ? $0.device < $1.device : $0.account < $1.account
            }!
            let folded = group.filter { $0.device != newest.device }
            dropped.formUnion(folded.map(\.id))
            copies[newest.id] = folded.count
        }
        return accounts.filter { !dropped.contains($0.id) }.map { ($0, copies[$0.id] ?? 0) }
    }
}
