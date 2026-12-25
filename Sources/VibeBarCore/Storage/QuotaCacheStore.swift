import Foundation

public enum QuotaCacheStore {
    struct StoredQuota: Codable {
        var tool: ToolType
        var buckets: [QuotaBucket]
        var plan: String?
        var queriedAt: Date
        var readingID: UUID?
        var mixedSources: Bool?
        var requiresBindingForEmailTag: Bool?
        var breaksSubjectContinuity: Bool?
        var chatGPTChat: ChatGPTChatSummary?
        var resetCredits: ResetCredits?
        var ollamaCredits: OllamaCreditUsage?
        var subscriptionCredits: SubscriptionCredits?
        /// When `subscriptionCredits` was read. `queriedAt` also moves when a
        /// single bucket is replaced. Older caches lack it and use `queriedAt`.
        var subscriptionCreditsReadAt: Date?
        var subscriptionCreditsObservedAt: Date?
        var amountProviderScope: String?
        var apiCredits: APICredits?
        /// The daily usage split (ChatGPT Agentic). Decoded leniently: a
        /// copy this build cannot read is dropped, never the quota.
        var usageBreakdown: QuotaUsageBreakdown?

        private enum CodingKeys: String, CodingKey {
            case tool, buckets, plan, queriedAt, chatGPTChat, resetCredits, ollamaCredits, usageBreakdown
            case subscriptionCredits, readingID, mixedSources, breaksSubjectContinuity, requiresBindingForEmailTag, subscriptionCreditsReadAt
            case apiCredits, subscriptionCreditsObservedAt, amountProviderScope
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            tool = try c.decode(ToolType.self, forKey: .tool)
            buckets = try c.decode([QuotaBucket].self, forKey: .buckets)
            plan = try c.decodeIfPresent(String.self, forKey: .plan)
            queriedAt = try c.decode(Date.self, forKey: .queriedAt)
            readingID = try? c.decodeIfPresent(UUID.self, forKey: .readingID)
            requiresBindingForEmailTag = try? c.decodeIfPresent(Bool.self, forKey: .requiresBindingForEmailTag)
            mixedSources = try? c.decodeIfPresent(Bool.self, forKey: .mixedSources)
            breaksSubjectContinuity = try? c.decodeIfPresent(Bool.self, forKey: .breaksSubjectContinuity)
            chatGPTChat = try c.decodeIfPresent(ChatGPTChatSummary.self, forKey: .chatGPTChat)
            resetCredits = try c.decodeIfPresent(ResetCredits.self, forKey: .resetCredits)
            ollamaCredits = try c.decodeIfPresent(OllamaCreditUsage.self, forKey: .ollamaCredits)
            subscriptionCredits = try? c.decodeIfPresent(SubscriptionCredits.self, forKey: .subscriptionCredits)
            subscriptionCreditsReadAt = try? c.decodeIfPresent(Date.self, forKey: .subscriptionCreditsReadAt)
            subscriptionCreditsObservedAt = try? c.decodeIfPresent(Date.self, forKey: .subscriptionCreditsObservedAt)
            amountProviderScope = try? c.decodeIfPresent(String.self, forKey: .amountProviderScope)
            apiCredits = try? c.decodeIfPresent(APICredits.self, forKey: .apiCredits)
            usageBreakdown = (try? c.decodeIfPresent(QuotaUsageBreakdown.self, forKey: .usageBreakdown)) ?? nil
        }

        init(_ quota: AccountQuota) {
            self.tool = quota.tool
            self.buckets = Self.normalizedBuckets(quota.buckets, tool: quota.tool)
            self.plan = quota.plan
            self.queriedAt = quota.queriedAt
            self.readingID = quota.readingID
            self.requiresBindingForEmailTag = quota.requiresBindingForEmailTag ? true : nil
            self.mixedSources = quota.emailCoversAllBuckets ? nil : true
            self.breaksSubjectContinuity = quota.breaksSubjectContinuity ? true : nil
            self.chatGPTChat = quota.chatGPTChat
            self.resetCredits = quota.resetCredits
            self.ollamaCredits = quota.ollamaCredits
            self.subscriptionCredits = quota.providerExtras?.subscriptionCredits
            self.subscriptionCreditsReadAt = subscriptionCredits == nil ? nil : quota.providerExtras?.updatedAt
            self.subscriptionCreditsObservedAt = quota.providerExtras?.subscriptionCreditsObservedAt
            self.amountProviderScope = quota.amountProviderScope
            self.apiCredits = quota.providerExtras?.tool == quota.tool ? quota.providerExtras?.apiCredits : nil
            self.usageBreakdown = quota.usageBreakdown
        }

        func quota(accountId: String) -> AccountQuota {
            var quota = AccountQuota(
                accountId: accountId,
                tool: tool,
                buckets: Self.normalizedBuckets(buckets, tool: tool),
                plan: plan,
                email: nil,
                queriedAt: queriedAt,
                error: nil,
                providerExtras: subscriptionCredits != nil || apiCredits != nil
                    ? ProviderExtras(tool: tool, updatedAt: subscriptionCreditsReadAt ?? queriedAt,
                                     ollamaCredits: tool == .ollama ? ollamaCredits : nil,
                                     subscriptionCredits: subscriptionCredits, apiCredits: apiCredits,
                                     subscriptionCreditsObservedAt: subscriptionCreditsObservedAt)
                    : ollamaCredits.map {
                        ProviderExtras(tool: .ollama, updatedAt: queriedAt, ollamaCredits: $0)
                    },
                resetCredits: resetCredits,
                chatGPTChat: chatGPTChat,
                usageBreakdown: usageBreakdown
            )
            quota.readingID = readingID
            quota.amountProviderScope = amountProviderScope
            quota.requiresBindingForEmailTag = requiresBindingForEmailTag == true
            quota.emailCoversAllBuckets = mixedSources != true
            quota.breaksSubjectContinuity = breaksSubjectContinuity == true
            return quota
        }

        private static func normalizedBuckets(_ buckets: [QuotaBucket], tool: ToolType) -> [QuotaBucket] {
            guard tool == .gemini else { return buckets }
            return GeminiWebResponseParser.canonicalBucketOrder(buckets)
        }
    }

    public static func loadAll(accountIds: [String], base: URL = VibeBarLocalStore.baseDirectory) -> [String: AccountQuota] {
        var out: [String: AccountQuota] = [:]
        for accountId in Set(accountIds) {
            guard let quota = load(accountId: accountId, base: base) else { continue }
            out[accountId] = quota
        }
        return out
    }

    public static func load(accountId: String, base: URL = VibeBarLocalStore.baseDirectory) -> AccountQuota? {
        let currentURL = url(for: accountId, base: base)
        if FileManager.default.fileExists(atPath: currentURL.path) {
            guard let stored = try? VibeBarLocalStore.readJSON(StoredQuota.self, from: currentURL),
                  !RetiredQuotaProviders.contains(stored.tool) else { return nil }
            return stored.quota(accountId: accountId)
        }

        guard let legacy = try? VibeBarLocalStore.readJSON(AccountQuota.self, from: legacyURL(for: accountId, base: base)),
              !RetiredQuotaProviders.contains(legacy.tool) else {
            return nil
        }
        let sanitized = AccountQuota(
            accountId: accountId,
            tool: legacy.tool,
            buckets: legacy.buckets,
            plan: legacy.plan,
            email: nil,
            queriedAt: legacy.queriedAt,
            error: nil,
            providerExtras: nil
        )
        do {
            try save(sanitized, base: base)
        } catch {
            SafeLog.warn("Migrating quota cache failed: \(SafeLog.sanitize(error.localizedDescription))")
        }
        return sanitized
    }

    static func cacheFileComponent(for accountId: String) -> String {
        PrivacyPreservingHash.fileComponent(prefix: "quota-v1", rawValue: accountId)
    }

    public static func save(_ quota: AccountQuota, base: URL = VibeBarLocalStore.baseDirectory) throws {
        let currentURL = url(for: quota.accountId, base: base)
        let legacyURL = legacyURL(for: quota.accountId, base: base)
        let quarantine = LastGoodStateFile(url: currentURL, maxBytes: .max)
        let now = Date()
        try preserveUndecodable(StoredQuota.self, at: currentURL, in: quarantine, now: now)
        try preserveUndecodable(AccountQuota.self, at: legacyURL, in: quarantine, now: now)
        try VibeBarLocalStore.writeJSON(StoredQuota(quota), to: currentURL, base: base)
        try? VibeBarLocalStore.deleteFile(at: legacyURL)
    }

    private static func preserveUndecodable<T: Decodable>(
        _ type: T.Type, at url: URL, in quarantine: LastGoodStateFile, now: Date
    ) throws {
        do {
            _ = try VibeBarLocalStore.readJSON(type, from: url)
        } catch CocoaError.fileReadNoSuchFile {
            // There is no previous generation to preserve.
        } catch {
            try quarantine.copyToQuarantine(from: url, now: now)
        }
    }

    public static func delete(accountId: String, base: URL = VibeBarLocalStore.baseDirectory) throws {
        let currentURL = url(for: accountId, base: base)
        try VibeBarLocalStore.deleteFile(at: currentURL)
        try VibeBarLocalStore.deleteFile(at: legacyURL(for: accountId, base: base))
        let directory = currentURL.deletingLastPathComponent()
        for name in LastGoodStateFile(url: currentURL, maxBytes: .max).quarantinedNames() {
            try VibeBarLocalStore.deleteFile(at: directory.appendingPathComponent(name))
        }
    }

    /// Remove `quota-v1-<sha256>.json.sb-XXXXXXXX-YYYYYY` files: the
    /// temporaries of an `.atomic` save that was killed before its rename.
    /// Only that exact shape, only directly in the quota directory, and only
    /// once it is old enough that no write can still be using it.
    @discardableResult
    public static func sweepAtomicWriteLeftovers(
        in directory: URL = VibeBarLocalStore.quotaDirectory,
        now: Date = Date()
    ) -> Int {
        AtomicWriteLeftovers.sweep(in: directory, targets: isCacheFileName, now: now)
    }

    static func isCacheFileName(_ name: String) -> Bool {
        name.range(of: #"^quota-v1-[0-9a-f]{64}\.json$"#, options: .regularExpression) != nil
    }

    private static func url(for accountId: String, base: URL) -> URL {
        VibeBarLocalStore.QuotaPaths(base: base).quotaDirectory
            .appendingPathComponent(cacheFileComponent(for: accountId))
            .appendingPathExtension("json")
    }

    private static func legacyURL(for accountId: String, base: URL) -> URL {
        VibeBarLocalStore.QuotaPaths(base: base).quotaDirectory
            .appendingPathComponent(VibeBarLocalStore.safeFileComponent(accountId))
            .appendingPathExtension("json")
    }
}
