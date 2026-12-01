import Foundation

/// How the Usage page lays out its quota section.
public enum UsageQuotaLayout: String, Codable, CaseIterable, Sendable {
    case cards
    case table
}

/// The Usage page's display choices. Display only: none of these changes a
/// number, a read or another surface. Written only when the user clicks one
/// of its controls, never from a refresh.
public struct UsagePageSettings: Codable, Equatable, Sendable {
    public static let `default` = UsagePageSettings()

    /// Used or remaining in the quota section. `nil` follows the app-wide
    /// `AppSettings.displayMode`, so the page matches the popover until the
    /// user picks one here.
    public var quotaDisplayMode: DisplayMode?
    public var quotaLayout: UsageQuotaLayout
    /// Account names (e-mails, ids, aliases) drawn masked.
    public var masksAccountNames: Bool

    public init(quotaDisplayMode: DisplayMode? = nil, quotaLayout: UsageQuotaLayout = .cards, masksAccountNames: Bool = false) {
        self.quotaDisplayMode = quotaDisplayMode
        self.quotaLayout = quotaLayout
        self.masksAccountNames = masksAccountNames
    }

    private enum CodingKeys: String, CodingKey {
        case quotaDisplayMode, quotaLayout, masksAccountNames
    }

    /// Lossy per field: a value a newer build wrote that this one does not
    /// know falls back to its default rather than dropping the group.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        quotaDisplayMode = try? c.decodeIfPresent(DisplayMode.self, forKey: .quotaDisplayMode)
        quotaLayout = (try? c.decodeIfPresent(UsageQuotaLayout.self, forKey: .quotaLayout)) ?? .cards
        masksAccountNames = (try? c.decodeIfPresent(Bool.self, forKey: .masksAccountNames)) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(quotaDisplayMode, forKey: .quotaDisplayMode)
        try c.encode(quotaLayout, forKey: .quotaLayout)
        try c.encode(masksAccountNames, forKey: .masksAccountNames)
    }

    public func displayMode(appDefault: DisplayMode) -> DisplayMode {
        quotaDisplayMode ?? appDefault
    }
}

/// An account label as the quota section draws it.
public enum UsageAccountLabel {
    /// `EmailMasker` for an address; for any other label (an alias, an
    /// account id) its first character and bullets, the masker's own rule
    /// for text without an `@`.
    public static func display(_ label: String?, masked: Bool) -> String? {
        guard let label = label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else { return nil }
        return masked ? EmailMasker.mask(label) : label
    }
}

/// One quota window as a row of the quota table.
public struct UsageQuotaTableRow: Sendable, Equatable, Identifiable {
    /// What the row's amount column can honestly draw.
    public enum Amount: Sendable, Equatable {
        /// A measured percent, already per the display mode, in 0…100.
        case percent(Double)
        /// A counted allowance with no percent: the count of `side` (the
        /// display mode's side when the provider reports it, else the side
        /// it does report). `partial` when the count's history was not
        /// fully read, `estimated` when the provider says so.
        case count(Int, side: DisplayMode, partial: Bool, estimated: Bool)
        /// Neither a percent nor a count is known.
        case unknown
    }

    public var tool: ToolType
    /// The quota-side name: the SubProvider (`ToolType.quotaSubProviderName`),
    /// or "X Subscription" for the pool Grok and Cursor share — never a
    /// harness or local tool name.
    public var providerName: String
    public var accountId: String
    public var accountLabel: String?
    public var plan: String?
    public var bucketID: String
    /// The bucket's contract title ("Weekly", "Sonnet"); the App localizes
    /// window words through `QuotaGroupLabelLocalizer` when it draws it.
    public var bucketTitle: String
    /// The bucket's group ("Sonnet", "Opus"), nil for a headline window.
    public var groupTitle: String?
    public var amount: Amount
    /// The window has not begun (`QuotaBucket.notStarted`): no countdown.
    public var notStarted: Bool
    /// The reset a countdown may be drawn to (`QuotaBucket.countdownResetAt`),
    /// nil for a window that has not started.
    public var resetAt: Date?

    public var id: String { "\(accountId)|\(bucketID)" }

    /// The percent drawn, nil when the row has none.
    public var shownPercent: Double? {
        if case .percent(let value) = amount { return value }
        return nil
    }
}

public enum UsageQuotaTable {
    public struct Account: Sendable, Equatable {
        public var tool: ToolType
        public var accountId: String
        public var label: String?
        public var plan: String?
        public var buckets: [QuotaBucket]
        /// A name that replaces the SubProvider's for the whole account
        /// ("X Subscription" once the shared pool is folded in).
        public var nameOverride: String?

        public init(tool: ToolType, accountId: String, label: String?, plan: String?, buckets: [QuotaBucket], nameOverride: String? = nil) {
            self.tool = tool
            self.accountId = accountId
            self.label = label
            self.plan = plan
            self.buckets = buckets
            self.nameOverride = nameOverride
        }

        /// The card's title: the quota-side name, never `ToolType.displayName`
        /// (which is the local tool, "Codex" / "Claude Code").
        public var name: String { nameOverride ?? tool.quotaSubProviderName() }

        /// A bucket's provider column in the table.
        public func name(for bucket: QuotaBucket) -> String {
            nameOverride ?? tool.quotaSubProviderName(bucketID: bucket.id)
        }
    }

    /// Folds the X Subscription pool that Grok and a unified Cursor seat
    /// both report into one reading, as the Overview and provider pages do.
    ///
    /// `pool` is `SharedPoolSummary.make` for the two accounts named, which
    /// only exists when both read the same pool. Grok's account then
    /// carries the pool (Cursor's finer percent) under "X Subscription",
    /// and Cursor's account drops its copy, leaving the account out if
    /// nothing else remains. Without a pool the accounts pass unchanged.
    ///
    /// `subsumesCursorAccount` is The X Subscription proper
    /// (`XSubscriptionPolicy.isUnified`): Grok's account is the pool by
    /// itself and Cursor's account is left out whole, whatever it cached.
    public static func foldingSharedPool(
        _ accounts: [Account],
        pool: SharedPoolSummary?,
        grokAccountId: String?,
        cursorAccountId: String?,
        subsumesCursorAccount: Bool = false
    ) -> [Account] {
        guard let pool, let grokAccountId else { return accounts }
        guard subsumesCursorAccount || cursorAccountId != nil else { return accounts }
        let cursorPlan = subsumesCursorAccount
            ? nil
            : accounts.first { $0.tool == .cursor && $0.accountId == cursorAccountId }?.plan
        return accounts.compactMap { account in
            var account = account
            if account.tool == .grok, account.accountId == grokAccountId {
                account.buckets = account.buckets.map { $0.id == pool.bucket.id ? pool.bucket : $0 }
                account.nameOverride = SharedPoolSummary.subProviderName
                account.plan = account.plan ?? cursorPlan
            } else if account.tool == .cursor, subsumesCursorAccount {
                return nil
            } else if account.tool == .cursor, account.accountId == cursorAccountId {
                account.buckets.removeAll { $0.id == "grok_bot_weekly" }
                if account.buckets.isEmpty { return nil }
            }
            return account
        }
    }

    public static func shownPercent(used: Double, mode: DisplayMode) -> Double {
        let used = max(0, min(100, used.isFinite ? used : 0))
        return mode == .used ? used : 100 - used
    }

    /// The amount a bucket can draw: its percent only when the provider
    /// measured one (`hasPercentage`); `usedPercent` is a placeholder
    /// otherwise and is never shown.
    public static func amount(_ bucket: QuotaBucket, tool: ToolType, mode: DisplayMode) -> UsageQuotaTableRow.Amount {
        if bucket.hasPercentage {
            return .percent(shownPercent(used: bucket.displayPercent(.used, tool: tool), mode: mode))
        }
        guard let quantity = bucket.quantity else { return .unknown }
        let partial = !quantity.coverageComplete
        let other: DisplayMode = mode == .used ? .remaining : .used
        // A partial count's remaining side is not known; only what was
        // counted is.
        if !partial, let value = quantity.value(mode) {
            return .count(value, side: mode, partial: false, estimated: quantity.isEstimated)
        }
        if let value = quantity.value(partial ? .used : other) {
            return .count(value, side: partial ? .used : other, partial: partial, estimated: quantity.isEstimated)
        }
        return .unknown
    }

    /// One row per bucket, accounts in the order given, each account's
    /// headline windows first and then its groups, as its card draws them.
    public static func rows(
        _ accounts: [Account],
        mode: DisplayMode,
        masked: Bool,
        groupTitle: (String) -> String = { $0 }
    ) -> [UsageQuotaTableRow] {
        accounts.flatMap { account in
            QuotaBucketGroups.ordered(account.buckets, title: groupTitle).map { bucket in
                UsageQuotaTableRow(
                    tool: account.tool,
                    providerName: account.name(for: bucket),
                    accountId: account.accountId,
                    accountLabel: UsageAccountLabel.display(account.label, masked: masked),
                    plan: account.plan,
                    bucketID: bucket.id,
                    bucketTitle: bucket.title,
                    groupTitle: bucket.groupTitle.map(groupTitle),
                    amount: amount(bucket, tool: account.tool, mode: mode),
                    notStarted: bucket.notStarted,
                    resetAt: bucket.countdownResetAt
                )
            }
        }
    }
}
