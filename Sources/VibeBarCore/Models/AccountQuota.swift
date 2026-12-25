import Foundation

public struct AccountQuota: Codable, Hashable, Sendable {
    public var accountId: String
    public var tool: ToolType
    public var buckets: [QuotaBucket]
    public var plan: String?
    public var email: String?
    // Persisted by QuotaCacheStore alongside a sanitized snapshot.
    public internal(set) var readingID: UUID?
    // The organization that actually served a web reading. Persist only its
    // local fingerprint, never the provider's original identifier.
    var amountProviderID: String?
    var amountProviderScope: String?

    mutating func bindAmountProviderID(_ id: String) {
        amountProviderID = id
        amountProviderScope = Self.amountScope(for: id)
    }

    static func amountScope(for id: String) -> String {
        PrivacyPreservingHash.fileComponent(prefix: "quota-amount-scope", rawValue: id)
    }

    var emailCoversAllBuckets = true
    var requiresBindingForEmailTag = false
    var breaksSubjectContinuity = false
    public var queriedAt: Date
    public var error: QuotaError?
    public var providerExtras: ProviderExtras?
    /// Usage-limit reset credits (Codex, Claude, Grok). Nil when the provider
    /// has none or the account returned no reset-credit data.
    public var resetCredits: ResetCredits?
    public var chatGPTChat: ChatGPTChatSummary?
    /// How the account's use split by feature, surface and model, from the
    /// provider's per-day analytics (Codex today). Nil when there is none.
    public var usageBreakdown: QuotaUsageBreakdown?
    /// Grok only: whether xAI bills this account on The X Subscription — one
    /// weekly pool shared by Grok (Chat, Imagine, Voice, Bot, Build) and
    /// Cursor. `nil` when this refresh carried no signal either way (see
    /// `GrokQuotaAdapter.xSubscriptionFlag`); `XSubscriptionPolicy` reads it.
    public var xSubscription: Bool?

    public init(
        accountId: String,
        tool: ToolType,
        buckets: [QuotaBucket],
        plan: String? = nil,
        email: String? = nil,
        queriedAt: Date = Date(),
        error: QuotaError? = nil,
        providerExtras: ProviderExtras? = nil,
        resetCredits: ResetCredits? = nil,
        chatGPTChat: ChatGPTChatSummary? = nil,
        usageBreakdown: QuotaUsageBreakdown? = nil,
        xSubscription: Bool? = nil
    ) {
        self.accountId = accountId
        self.tool = tool
        self.buckets = buckets
        self.plan = VisibleSecretRedactor.dropIfSensitive(plan)
        self.email = email
        self.queriedAt = queriedAt
        self.error = error
        self.providerExtras = providerExtras
        self.resetCredits = resetCredits
        self.chatGPTChat = chatGPTChat
        self.usageBreakdown = usageBreakdown
        self.xSubscription = xSubscription
    }

    public var ollamaCredits: OllamaCreditUsage? {
        guard tool == .ollama, providerExtras?.tool == .ollama,
              let credits = providerExtras?.ollamaCredits, credits.hasReportedAmounts
        else { return nil }
        return credits
    }

    public var tokenPass: TokenPassCredit? {
        guard tool == .vercelTokenPass, providerExtras?.tool == tool else { return nil }
        return providerExtras?.tokenPass
    }

    public var apiCredits: APICredits? {
        guard providerExtras?.tool == tool, let credits = providerExtras?.apiCredits,
              credits.hasAmounts else { return nil }
        return credits
    }

    public var hasUsageData: Bool {
        !buckets.isEmpty || ollamaCredits != nil || tokenPass != nil || apiCredits != nil
    }

    /// The last promotional cycle may end without a reset. A retained
    /// snapshot must stop offering its windows once the grant itself ends.
    func removingExpiredGrants(at now: Date) -> AccountQuota {
        guard tool == .claude else { return self }
        func expired(_ bucket: QuotaBucket) -> Bool {
            if let deadline = bucket.grantExpiresAt { return deadline <= now }
            // Caches written before windows carried their own deadline.
            guard case let .claude(_, promotions) = providerExtras?.subscriptionCredits else { return false }
            return promotions.contains { $0.bucketID == bucket.id && ($0.expiresAt ?? .distantFuture) <= now }
        }
        guard buckets.contains(where: expired) else { return self }
        var copy = self
        copy.buckets.removeAll(where: expired)
        return copy
    }

    public func bucket(id: String) -> QuotaBucket? {
        buckets.first { $0.id == id }
    }

    public var primaryBucket: QuotaBucket? {
        bucket(id: "five_hour") ?? buckets.first
    }

    public var weeklyBucket: QuotaBucket? {
        bucket(id: "weekly")
    }

    enum CodingKeys: String, CodingKey {
        case accountId, tool, buckets, plan, email, queriedAt, error, providerExtras, resetCredits, chatGPTChat
        case usageBreakdown
        case xSubscription
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accountId = try c.decode(String.self, forKey: .accountId)
        tool = try c.decode(ToolType.self, forKey: .tool)
        buckets = try c.decode([QuotaBucket].self, forKey: .buckets)
        plan = VisibleSecretRedactor.dropIfSensitive(try c.decodeIfPresent(String.self, forKey: .plan))
        email = try c.decodeIfPresent(String.self, forKey: .email)
        queriedAt = try c.decode(Date.self, forKey: .queriedAt)
        providerExtras = try c.decodeIfPresent(ProviderExtras.self, forKey: .providerExtras)
        resetCredits = try c.decodeIfPresent(ResetCredits.self, forKey: .resetCredits)
        chatGPTChat = try c.decodeIfPresent(ChatGPTChatSummary.self, forKey: .chatGPTChat)
        // Optional analytics: a copy this build cannot read must never cost
        // the quota it rides on.
        usageBreakdown = (try? c.decodeIfPresent(QuotaUsageBreakdown.self, forKey: .usageBreakdown)) ?? nil
        xSubscription = (try? c.decodeIfPresent(Bool.self, forKey: .xSubscription)) ?? nil
        error = nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(accountId, forKey: .accountId)
        try c.encode(tool, forKey: .tool)
        try c.encode(buckets, forKey: .buckets)
        try c.encodeIfPresent(plan, forKey: .plan)
        try c.encodeIfPresent(email, forKey: .email)
        try c.encode(queriedAt, forKey: .queriedAt)
        try c.encodeIfPresent(providerExtras, forKey: .providerExtras)
        try c.encodeIfPresent(resetCredits, forKey: .resetCredits)
        try c.encodeIfPresent(chatGPTChat, forKey: .chatGPTChat)
        try c.encodeIfPresent(usageBreakdown, forKey: .usageBreakdown)
        try c.encodeIfPresent(xSubscription, forKey: .xSubscription)
    }
}
