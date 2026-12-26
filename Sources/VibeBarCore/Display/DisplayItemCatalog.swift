import Foundation

/// One data source a person can switch on or off: a subscription's quota, the
/// credits that come with it, a developer platform's balance, or a whole
/// product. The raw value is a key in `settings.json` (`displayItems`) and
/// follows `<SubProvider or company id>/<what>`; never rename one.
public struct DisplayItemID: RawRepresentable, Hashable, Sendable, Comparable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    private init(_ subProvider: SubProviderID, _ part: String) { rawValue = subProvider.rawValue + "/" + part }
    private init(_ company: CompanyID, _ part: String) { rawValue = company.rawValue + "/" + part }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public static let chatGPTQuota = Self(.chatGPTAgentic, "quota")
    public static let chatGPTCredits = Self(.chatGPTAgentic, "subscription-credits")
    public static let openAIAPICredits = Self(CompanyID.openAI, "api-credits")
    public static let claudeQuota = Self(.claude, "quota")
    public static let claudeCredits = Self(.claude, "subscription-credits")
    public static let anthropicAPICredits = Self(CompanyID.anthropic, "api-credits")
    public static let claudeDuet = Self(.claude, "duet")
    public static let geminiWebQuota = Self(.geminiWeb, "quota")
    public static let antigravityQuota = Self(SubProviderID.antigravity, "quota")
    /// Google Cloud sells no subscription, so it has no SubProvider id.
    public static let googleCloudCredits = Self(rawValue: "google-cloud/credits")
    public static let grokAll = Self(SubProviderID.grok, "all")
    public static let museCodeQuota = Self(.museCode, "quota")
    public static let museAgentQuota = Self(.museAgent, "quota")
    public static let devinQuota = Self(SubProviderID.devin, "quota")
    public static let mistralVibeQuota = Self(.mistralVibe, "quota")

    /// Not a source: marks a company that was hidden while hiding covered the
    /// pages only, and that a saved menu bar, mini window or E-ink layout
    /// still draws. Written once by `AppSettings.migrateDisplayItems`, and
    /// cleared the first time the person sets the company's own switch.
    static func savedLayouts(of company: ToolType) -> Self {
        Self(rawValue: "company-" + company.rawValue + "/saved-layouts")
    }
}

/// How one source maps onto what the app reads.
public struct DisplayItem: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// The windows of a subscription.
        case subscriptionQuota
        /// The balances that travel with a subscription's account reading.
        case subscriptionCredits
        /// A developer platform's balance, read by its own console reader.
        /// `AppSettings.enabledConsoleCredits` is where its switch lives.
        case apiCredits(ConsoleCreditProvider)
        /// A product with nothing else to switch: its windows, and its rows
        /// in the usage and cost summaries.
        case product
    }

    public let id: DisplayItemID
    /// The company page it belongs to (`ToolType.coreProviderRepresentatives`).
    public let company: ToolType
    public let kind: Kind
    /// The quota accounts it covers.
    public let tools: [ToolType]
    /// The buckets it covers, or nil for every bucket no sibling claims.
    public let bucketIDs: Set<String>?
    public let isOnByDefault: Bool

    init(_ id: DisplayItemID, _ company: ToolType, _ kind: Kind, tools: [ToolType] = [],
         bucketIDs: Set<String>? = nil, isOnByDefault: Bool = true) {
        self.id = id
        self.company = company
        self.kind = kind
        self.tools = tools
        self.bucketIDs = bucketIDs
        self.isOnByDefault = isOnByDefault
    }

    /// Whether its company page has a switch above the list of sources. With
    /// one source there would be two switches for the same thing.
    public var hasCompanySwitch: Bool { DisplayItemCatalog.sources(of: company).count > 1 }

    /// Whether switching it touches quota buckets.
    public var coversBuckets: Bool {
        switch kind {
        case .subscriptionQuota, .product: true
        case .subscriptionCredits, .apiCredits: false
        }
    }
}

/// Every source with a switch, in the order its company page lists them.
///
/// Misc providers are not here: each instance carries its own
/// `MiscProviderInstance.isVisible`.
public enum DisplayItemCatalog {
    public static let duetBucketIDs: Set<String> = ["duet_daily", "duet_weekly"]

    public static let all: [DisplayItem] = [
        DisplayItem(.chatGPTQuota, .codex, .subscriptionQuota, tools: [.codex]),
        DisplayItem(.chatGPTCredits, .codex, .subscriptionCredits, tools: [.codex]),
        DisplayItem(.openAIAPICredits, .codex, .apiCredits(.openAI), isOnByDefault: false),
        DisplayItem(.claudeQuota, .claude, .subscriptionQuota, tools: [.claude]),
        DisplayItem(.claudeCredits, .claude, .subscriptionCredits, tools: [.claude]),
        DisplayItem(.anthropicAPICredits, .claude, .apiCredits(.anthropic), isOnByDefault: false),
        DisplayItem(.claudeDuet, .claude, .subscriptionQuota, tools: [.claude], bucketIDs: duetBucketIDs),
        DisplayItem(.geminiWebQuota, .gemini, .product, tools: [.gemini]),
        DisplayItem(.antigravityQuota, .gemini, .product, tools: [.antigravity]),
        DisplayItem(.googleCloudCredits, .gemini, .apiCredits(.googleCloud), isOnByDefault: false),
        DisplayItem(.grokAll, .grok, .product, tools: [.grok, .cursor]),
        DisplayItem(.museCodeQuota, .muse, .product, tools: [.muse]),
        DisplayItem(.museAgentQuota, .muse, .product, tools: [.museAgent]),
        DisplayItem(.devinQuota, .devin, .product, tools: [.devin]),
        DisplayItem(.mistralVibeQuota, .mistralVibe, .product, tools: [.mistralVibe]),
    ]

    public static func item(_ id: DisplayItemID) -> DisplayItem? { all.first { $0.id == id } }

    /// The source of a developer platform's balance.
    public static func item(_ provider: ConsoleCreditProvider) -> DisplayItem? {
        all.first { $0.kind == .apiCredits(provider) }
    }

    /// The switches of one company's Settings page.
    public static func sources(of company: ToolType) -> [DisplayItem] {
        guard let representative = company.coreProviderRepresentative else { return [] }
        return all.filter { $0.company == representative }
    }

    /// The source a bucket is drawn for.
    public static func item(tool: ToolType, bucketID: String) -> DisplayItem? {
        let candidates = all.filter { $0.coversBuckets && $0.tools.contains(tool) }
        return candidates.first { $0.bucketIDs?.contains(bucketID) == true }
            ?? candidates.first { $0.bucketIDs == nil }
    }
}

extension DisplayItem {
    /// What the source is called, in Settings and beside its figures.
    public var name: String {
        switch id {
        case .chatGPTQuota, .claudeQuota: L10n.Settings.Sources.subscriptionQuota
        case .chatGPTCredits, .claudeCredits: L10n.Quota.Credits.subscription
        case .openAIAPICredits, .anthropicAPICredits: L10n.Quota.Wallet.apiBalance
        case .googleCloudCredits: L10n.Quota.Wallet.gcpCredits
        case .claudeDuet: "Duet"
        // One switch for the family, named after the product it became.
        case .grokAll: ToolType.cursor.quotaSubProviderName()
        default: tools.first?.quotaSubProviderName() ?? id.rawValue
        }
    }
}
