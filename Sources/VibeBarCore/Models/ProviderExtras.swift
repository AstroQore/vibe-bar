import Foundation

/// Additional balances and spend reported by a provider.
public struct ProviderExtras: Sendable, Equatable, Codable, Hashable {
    public let tool: ToolType
    public let creditsRemainingUSD: Double?     // Dollar balances eligible for USD alerts
    public internal(set) var subscriptionCredits: SubscriptionCredits?
    var subscriptionCreditsObservedAt: Date?
    public internal(set) var apiCredits: APICredits?
    public let creditsTopupURL: URL?            // direct link to the Buy Credits page
    public let extraUsageSpendUSD: Double?      // Claude / Gemini overage spend
    public let extraUsageLimitUSD: Double?      // overage cap
    public let extraUsageEnabled: Bool          // whether the user has opted in
    public let updatedAt: Date
    public let ollamaCredits: OllamaCreditUsage?
    public let tokenPass: TokenPassCredit?

    public init(
        tool: ToolType,
        creditsRemainingUSD: Double? = nil,
        creditsTopupURL: URL? = nil,
        extraUsageSpendUSD: Double? = nil,
        extraUsageLimitUSD: Double? = nil,
        extraUsageEnabled: Bool = false,
        updatedAt: Date = Date(),
        ollamaCredits: OllamaCreditUsage? = nil,
        tokenPass: TokenPassCredit? = nil,
        subscriptionCredits: SubscriptionCredits? = nil,
        apiCredits: APICredits? = nil,
        subscriptionCreditsObservedAt: Date? = nil
    ) {
        self.tool = tool
        self.creditsRemainingUSD = creditsRemainingUSD
        self.creditsTopupURL = creditsTopupURL
        self.extraUsageSpendUSD = extraUsageSpendUSD
        self.extraUsageLimitUSD = extraUsageLimitUSD
        self.extraUsageEnabled = extraUsageEnabled
        self.updatedAt = updatedAt
        self.ollamaCredits = ollamaCredits
        self.tokenPass = tokenPass
        self.subscriptionCredits = subscriptionCredits
        self.apiCredits = apiCredits
        self.subscriptionCreditsObservedAt = subscriptionCreditsObservedAt
    }

    private enum CodingKeys: String, CodingKey {
        case tool, creditsRemainingUSD, subscriptionCredits, apiCredits, creditsTopupURL, subscriptionCreditsObservedAt
        case extraUsageSpendUSD, extraUsageLimitUSD, extraUsageEnabled, updatedAt, ollamaCredits, tokenPass
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tool = try container.decode(ToolType.self, forKey: .tool)
        creditsRemainingUSD = try container.decodeIfPresent(Double.self, forKey: .creditsRemainingUSD)
        subscriptionCredits = try container.decodeIfPresent(SubscriptionCredits.self, forKey: .subscriptionCredits)
        creditsTopupURL = try container.decodeIfPresent(URL.self, forKey: .creditsTopupURL)
        extraUsageSpendUSD = try container.decodeIfPresent(Double.self, forKey: .extraUsageSpendUSD)
        extraUsageLimitUSD = try container.decodeIfPresent(Double.self, forKey: .extraUsageLimitUSD)
        extraUsageEnabled = try container.decode(Bool.self, forKey: .extraUsageEnabled)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        ollamaCredits = try container.decodeIfPresent(OllamaCreditUsage.self, forKey: .ollamaCredits)
        tokenPass = try container.decodeIfPresent(TokenPassCredit.self, forKey: .tokenPass)
        // An unsupported future wallet must not invalidate the cached quota.
        subscriptionCreditsObservedAt = try? container.decodeIfPresent(Date.self, forKey: .subscriptionCreditsObservedAt)
        apiCredits = try? container.decodeIfPresent(APICredits.self, forKey: .apiCredits)
    }

    public var hasAnyData: Bool {
        creditsRemainingUSD != nil || extraUsageSpendUSD != nil || subscriptionCredits != nil
            || ollamaCredits?.hasReportedAmounts == true || tokenPass != nil || apiCredits?.hasAmounts == true
    }
}

/// Dollar-denominated wallet observations from Ollama's settings page.
public struct OllamaCreditUsage: Codable, Hashable, Sendable {
    public let balanceUSD: Double?
    public let monthlyUsedUSD: Double?
    public let refillText: String?

    /// What a card may draw. Cost privacy withholds the balance and the
    /// month's spend, and a refill note that names a sum.
    public func displayed(hidesMoney: Bool) -> OllamaCreditUsage? {
        guard hidesMoney else { return self }
        guard let note = refillText.flatMap({ QuotaFigureTitle.detail($0, repeating: nil, hidesMoney: true) })
        else { return nil }
        return OllamaCreditUsage(balanceUSD: nil, monthlyUsedUSD: nil, refillText: note)
    }

    var hasReportedAmounts: Bool {
        [balanceUSD, monthlyUsedUSD].contains { amount in
            guard let amount else { return false }
            return amount.isFinite && amount >= 0
        }
    }
}

/// One hour in today's cost history.
public struct HourlyCostPoint: Sendable, Equatable, Codable, Identifiable {
    public let date: Date
    public let costUSD: Double
    public let totalTokens: Int

    public var id: Date { date }

    public init(date: Date, costUSD: Double, totalTokens: Int) {
        self.date = date
        self.costUSD = costUSD
        self.totalTokens = totalTokens
    }
}

/// A missing value means the requested interval is readable, even if
/// there were no requests. Raw values are part of the MCP contract.
public enum UsageHistoryIssue: String, Codable, Sendable {
    /// Just launched: the group's last totals have not been read yet.
    case reading
    case waitingForRepublication = "waiting_for_republication"
    case expired
    case unrecoverable
    case unavailable
}

public struct CostHistory: Sendable, Equatable {
    public let updating: Bool?
    public let issue: UsageHistoryIssue?
    public let tool: ToolType
    public let days: [DailyCostPoint]
    public let updatedAt: Date

    public init(tool: ToolType, days: [DailyCostPoint], updatedAt: Date = Date(), issue: UsageHistoryIssue? = nil, updating: Bool? = nil) {
        self.updating = updating
        self.issue = issue
        self.tool = tool
        self.days = days
        self.updatedAt = updatedAt
    }
}
