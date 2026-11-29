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
    public var tool: ToolType
    public var accountId: String
    public var accountLabel: String?
    public var plan: String?
    public var bucketID: String
    /// The bucket's contract title ("Weekly", "Sonnet"); the App localizes
    /// window words through `QuotaGroupLabelLocalizer` when it draws it.
    public var bucketTitle: String
    public var groupTitle: String?
    public var usedPercent: Double
    /// `usedPercent` or what is left, per the display mode, in 0…100.
    public var shownPercent: Double
    public var resetAt: Date?

    public var id: String { "\(accountId)|\(bucketID)" }
}

public enum UsageQuotaTable {
    public struct Account: Sendable, Equatable {
        public var tool: ToolType
        public var accountId: String
        public var label: String?
        public var plan: String?
        public var buckets: [QuotaBucket]

        public init(tool: ToolType, accountId: String, label: String?, plan: String?, buckets: [QuotaBucket]) {
            self.tool = tool
            self.accountId = accountId
            self.label = label
            self.plan = plan
            self.buckets = buckets
        }
    }

    public static func shownPercent(used: Double, mode: DisplayMode) -> Double {
        let used = max(0, min(100, used.isFinite ? used : 0))
        return mode == .used ? used : 100 - used
    }

    /// One row per bucket, accounts in the order given, buckets in the
    /// provider's order.
    public static func rows(_ accounts: [Account], mode: DisplayMode, masked: Bool) -> [UsageQuotaTableRow] {
        accounts.flatMap { account in
            account.buckets.map { bucket in
                UsageQuotaTableRow(
                    tool: account.tool,
                    accountId: account.accountId,
                    accountLabel: UsageAccountLabel.display(account.label, masked: masked),
                    plan: account.plan,
                    bucketID: bucket.id,
                    bucketTitle: bucket.title,
                    groupTitle: bucket.groupTitle,
                    usedPercent: bucket.usedPercent,
                    shownPercent: shownPercent(used: bucket.usedPercent, mode: mode),
                    resetAt: bucket.resetAt
                )
            }
        }
    }
}
