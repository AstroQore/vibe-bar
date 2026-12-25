import Foundation

public struct CodexQuotaAdapter: QuotaAdapter {
    public let tool: ToolType = .codex

    private let endpoint = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    private let session: URLSession
    private let credentialResolver: @Sendable (CredentialSource, AccountIdentity) throws -> CodexCredential
    /// Where the daily usage breakdown is kept and throttled; nil skips it.
    private let usageBreakdownStore: CodexUsageBreakdownStore?

    public init(
        session: URLSession = .shared,
        credentialResolver: (@Sendable (CredentialSource, AccountIdentity) throws -> CodexCredential)? = nil,
        usageBreakdownStore: CodexUsageBreakdownStore? = .shared
    ) {
        self.session = session
        self.credentialResolver = credentialResolver ?? Self.defaultResolver
        self.usageBreakdownStore = usageBreakdownStore
    }

    public func fetch(for account: AccountIdentity) async throws -> AccountQuota {
        var firstError: Error?
        for source in sourceOrder(for: account) {
            do {
                if source == .webCookie {
                    return try await fetchWithWebCookies(for: account)
                }
                return try await fetch(for: account, source: source)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        throw firstError ?? QuotaError.noCredential
    }

    private func fetch(for account: AccountIdentity, source: CredentialSource) async throws -> AccountQuota {
        var credential: CodexCredential
        do {
            credential = try credentialResolver(source, account)
            if source == .oauthCLI, credential.needsRefresh {
                credential = try await CodexOAuthTokenRefresher.refresh(credential, session: session)
                try? CodexCredentialReader.saveOAuth(credential)
            }
        } catch let qe as QuotaError {
            throw qe
        } catch {
            throw QuotaError.noCredential
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("codex-cli", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let id = credential.accountId, !id.isEmpty {
            request.setValue(id, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        request.timeoutInterval = 15

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            SafeLog.net("Codex quota fetch failed: \(SafeLog.sanitize(error.localizedDescription))")
            throw mapURLError(error)
        }

        let usageObservedAt = Date()
        let http = response as? HTTPURLResponse
        switch http?.statusCode {
        case .some(200), .none:
            break
        case .some(401), .some(403):
            throw QuotaError.needsLogin
        case .some(429):
            throw QuotaError.rateLimited
        case .some(let code) where code >= 500:
            throw QuotaError.network("server \(code)")
        case .some(let code):
            throw QuotaError.unknown("HTTP \(code)")
        }

        var buckets: [QuotaBucket]
        do {
            buckets = try CodexResponseParser.parse(data: data)
        } catch let qe as QuotaError {
            throw qe
        } catch {
            throw QuotaError.parseFailure(String(describing: error))
        }

        // Best effort, after the quota itself was read: a failure here keeps
        // the last copy (marked stale) or none, never the quota.
        let usageBreakdown = await resolveUsageBreakdown(
            accountKey: account.id,
            accessToken: credential.accessToken,
            accountId: credential.accountId,
            buckets: buckets
        )
        if let usageBreakdown {
            buckets = CodexUsageBreakdownSummarizer.apply(usageBreakdown, to: buckets)
        }

        let resetCredits = await resolveResetCredits(
            usageData: data, observedAt: usageObservedAt,
            accessToken: credential.accessToken,
            accountId: credential.accountId
        )
        .asyncMap { await withResetHistory($0, auth: .bearer(accessToken: credential.accessToken,
            accountId: credential.accountId), accountKey: account.id, buckets: buckets) }

        var quota = AccountQuota(
            accountId: account.id,
            tool: .codex,
            buckets: buckets,
            plan: CodexResponseParser.planType(data: data) ?? credential.plan ?? account.plan,
            email: credential.email ?? account.email,
            queriedAt: Date(),
            error: nil,
            providerExtras: CodexResponseParser.parseCredits(data: data, observedAt: usageObservedAt),
            resetCredits: resetCredits,
            usageBreakdown: usageBreakdown
        )
        if let id = credential.accountId, !id.isEmpty { quota.bindAmountProviderID(id) }
        return quota
    }

    /// The daily usage split (chatgpt.com Usage › Analytics), read with the
    /// bearer credential the quota read just used, through the store's
    /// throttle, and summarised against this read's weekly window.
    private func resolveUsageBreakdown(
        accountKey: String,
        accessToken: String,
        accountId: String?,
        buckets: [QuotaBucket]
    ) async -> QuotaUsageBreakdown? {
        guard let store = usageBreakdownStore else { return nil }
        let session = session
        let now = Date()
        guard let resolved = await store.resolve(accountKey: accountKey, now: now, fetch: {
            try await CodexUsageBreakdownFetcher.fetch(
                accessToken: accessToken, accountId: accountId, session: session, now: now)
        }) else { return nil }
        return CodexUsageBreakdownSummarizer.summarize(
            payload: resolved.payload,
            weekly: buckets.first { $0.id == CodexUsageBreakdownSummarizer.weeklyBucketID },
            fetchedAt: resolved.fetchedAt,
            isStale: resolved.isStale,
            now: now
        )
    }

    /// Resolve Codex manual reset credits. The inline `available_count` from the
    /// usage payload is free; when it's >= 1 we make a best-effort call to the
    /// dedicated endpoint to learn the next expiry. Returns nil when there's no
    /// reset-credit data at all, so the UI simply omits the row.
    private func resolveResetCredits(
        usageData: Data,
        observedAt: Date,
        accessToken: String,
        accountId: String?
    ) async -> ResetCredits? {
        guard let inlineCount = CodexResponseParser.parseResetCreditsAvailableCount(data: usageData) else {
            return nil
        }
        if let enriched = await CodexResetCreditsFetcher.fetch(
            accessToken: accessToken,
            accountId: accountId,
            session: session
        ) {
            return enriched
        }
        return ResetCredits(availableCount: inlineCount).observed(at: observedAt)
    }

    /// Adds the used / received record when `CodexResetCreditHistoryGate`
    /// says this refresh should read it. Any failure keeps the snapshot as
    /// it was, which is what every build before the record existed showed.
    private func withResetHistory(
        _ credits: ResetCredits,
        auth: CodexResetCreditHistoryFetcher.Auth,
        accountKey: String,
        buckets: [QuotaBucket]
    ) async -> ResetCredits {
        let gate = CodexResetCreditHistoryGate.shared
        guard await gate.shouldFetch(accountKey: accountKey, availableCount: credits.availableCount,
                                     buckets: buckets) else { return credits }
        guard let page = await CodexResetCreditHistoryFetcher.fetch(auth: auth, session: session) else {
            await gate.recordFailure(accountKey: accountKey)
            return credits
        }
        return CodexResetCreditHistoryFetcher.merge(page, into: credits)
    }

    private func fetchWithWebCookies(for account: AccountIdentity) async throws -> AccountQuota {
        let cookieHeader = try OpenAIWebCookieStore.readCookieHeader()
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("https://chatgpt.com/codex/settings/usage", forHTTPHeaderField: "Referer")
        request.setValue("chatgpt.com", forHTTPHeaderField: "Origin")
        request.setValue("VibeBar", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            SafeLog.net("OpenAI web quota fetch failed: \(SafeLog.sanitize(error.localizedDescription))")
            throw mapURLError(error)
        }

        let usageObservedAt = Date()
        let http = response as? HTTPURLResponse
        switch http?.statusCode {
        case .some(200), .none:
            break
        case .some(401), .some(403):
            throw QuotaError.needsLogin
        case .some(429):
            throw QuotaError.rateLimited
        case .some(let code) where code >= 500:
            throw QuotaError.network("server \(code)")
        case .some(let code):
            throw QuotaError.unknown("HTTP \(code)")
        }

        let buckets: [QuotaBucket]
        do {
            buckets = try CodexResponseParser.parse(data: data)
        } catch let qe as QuotaError {
            throw qe
        } catch {
            throw QuotaError.parseFailure(String(describing: error))
        }

        let detailedCredits = await CodexResetCreditsFetcher.fetch(
            cookieHeader: cookieHeader, accountId: account.accountId, session: session)
        let resetCredits = await (detailedCredits ?? CodexResponseParser.parseResetCreditsAvailableCount(data: data)
            .map { ResetCredits(availableCount: $0).observed(at: usageObservedAt) })
            .asyncMap { await withResetHistory($0, auth: .cookie(header: cookieHeader, accountId: account.accountId),
                                               accountKey: account.id, buckets: buckets) }

        return AccountQuota(
            accountId: account.id,
            tool: .codex,
            buckets: buckets,
            plan: CodexResponseParser.planType(data: data) ?? account.plan,
            email: account.email,
            queriedAt: Date(),
            error: nil,
            providerExtras: CodexResponseParser.parseCredits(data: data, observedAt: usageObservedAt),
            resetCredits: resetCredits
        )
    }

    @Sendable
    private static func defaultResolver(_ source: CredentialSource, _ account: AccountIdentity) throws -> CodexCredential {
        switch source {
        case .oauthCLI:
            return try CodexCredentialReader.loadFromOAuth()
        case .cliDetected:
            return try CodexCredentialReader.loadFromCLI()
        case .webCookie, .apiToken, .browserCookie, .manualCookie, .localProbe, .notConfigured:
            guard account.source == .cliDetected else { throw QuotaError.noCredential }
            return try CodexCredentialReader.loadFromCLI()
        }
    }

    private func sourceOrder(for account: AccountIdentity) -> [CredentialSource] {
        let raw: [CredentialSource]
        switch account.source {
        case .oauthCLI:
            raw = [.oauthCLI]
                + (account.allowsCLIFallback ? [.cliDetected] : [])
                + (account.allowsWebFallback ? [.webCookie] : [])
        case .cliDetected:
            raw = [.cliDetected]
                + (account.allowsOAuthFallback ? [.oauthCLI] : [])
                + (account.allowsWebFallback ? [.webCookie] : [])
        case .webCookie:
            raw = [.webCookie]
                + (account.allowsOAuthFallback ? [.oauthCLI] : [])
                + (account.allowsCLIFallback ? [.cliDetected] : [])
        case .apiToken, .browserCookie, .manualCookie, .localProbe, .notConfigured:
            raw = CodexSourcePlanner.resolve(mode: .auto)
        }
        var seen: Set<CredentialSource> = []
        return raw.filter { seen.insert($0).inserted }
    }
}

private extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async -> T) async -> T? {
        guard let value = self else { return nil }
        return await transform(value)
    }
}
