import Foundation

public struct ClaudeQuotaAdapter: QuotaAdapter {
    public let tool: ToolType = .claude

    private let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private let session: URLSession
    private let credentialResolver: @Sendable (CredentialSource, AccountIdentity) throws -> ClaudeCredential
    /// Best-effort refresh of the stored claude.ai cookie from the user's
    /// browser, used to self-heal an expired sessionKey on the web path.
    /// Returns true when a fresh cookie was imported. Injectable for tests.
    private let reimportWebCookieOnStale: @Sendable () async -> Bool
    private let storedWebCookieHeaders: @Sendable () -> [String]

    public init(
        session: URLSession = .shared,
        credentialResolver: (@Sendable (CredentialSource, AccountIdentity) throws -> ClaudeCredential)? = nil,
        reimportWebCookieOnStale: (@Sendable () async -> Bool)? = nil,
        storedWebCookieHeaders: @escaping @Sendable () -> [String] = { ClaudeWebCookieStore.candidateCookieHeaders() }
    ) {
        self.storedWebCookieHeaders = storedWebCookieHeaders
        self.session = session
        self.credentialResolver = credentialResolver ?? Self.defaultResolver
        self.reimportWebCookieOnStale = reimportWebCookieOnStale ?? Self.defaultWebCookieReimporter
    }

    /// Default cookie re-import: pull a fresh claude.ai sessionKey from the
    /// user's browser into the keychain store. Gated by
    /// `BrowserCookieAccessGate`, so it silently returns false (never prompts)
    /// when keychain access isn't granted — a user-initiated import still
    /// forces the prompt. Offloaded to a detached task to keep the SQLite /
    /// Keychain reads off the fetch's executor.
    @Sendable
    private static func defaultWebCookieReimporter() async -> Bool {
        await Task.detached(priority: .utility) {
            let imported = (try? ClaudeBrowserCookieImporter.importAndStoreFromBrowsers()) ?? nil
            return imported != nil
        }.value
    }

    public func fetch(for account: AccountIdentity) async throws -> AccountQuota {
        var firstError: Error?
        for source in sourceOrder(for: account) {
            do {
                switch source {
                case .webCookie:
                    return try await fetchWithWebCookies(for: account)
                case .oauthCLI, .cliDetected:
                    return try await fetchWithOAuthCredential(for: account, source: source)
                case .apiToken, .browserCookie, .manualCookie, .localProbe, .notConfigured:
                    continue
                }
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        throw firstError ?? QuotaError.noCredential
    }

    private func fetchWithOAuthCredential(for account: AccountIdentity, source: CredentialSource) async throws -> AccountQuota {
        let credential: ClaudeCredential
        do {
            credential = try credentialResolver(source, account)
        } catch let qe as QuotaError {
            throw qe
        } catch {
            throw QuotaError.noCredential
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            SafeLog.net("Claude quota fetch failed: \(SafeLog.sanitize(error.localizedDescription))")
            throw mapURLError(error)
        }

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
            buckets = try ClaudeResponseParser.parse(data: data)
        } catch let qe as QuotaError {
            throw qe
        } catch {
            throw QuotaError.parseFailure(String(describing: error))
        }
        // Daily Routines lives on a different endpoint (claude.ai web cookie).
        // Fold it in only when the budget call actually returns data — Claude
        // dropped Daily Routines from the usage surface, so a forced placeholder
        // would just show a misleading "100%".
        if let routines = await ClaudeRoutinesFetcher.fetch(session: session) {
            replaceRoutinesBucket(in: &buckets, with: routinesBucket(from: routines))
        }
        let extras = ClaudeResponseParser.parseExtraUsage(data: data)

        return AccountQuota(
            accountId: account.id,
            tool: .claude,
            buckets: buckets,
            plan: ProviderPlanDisplay.claudeDisplayName(rateLimitTier: credential.rateLimitTier) ?? account.plan,
            email: account.email,
            queriedAt: Date(),
            error: nil,
            providerExtras: extras
        )
    }

    /// Build a QuotaBucket from a Daily Routines budget snapshot. The slot is
    /// labeled "Today X / 15" (used count / limit) so the user can see the
    /// raw count instead of just the percentage.
    private func routinesBucket(from result: ClaudeRoutinesFetcher.Result) -> QuotaBucket {
        QuotaBucket(
            id: "daily_routines",
            title: "Today · \(result.used) / \(result.limit)",
            shortLabel: "\(result.used)/\(result.limit)",
            usedPercent: result.usedPercent,
            resetAt: Self.nextRoutineResetDate(),
            rawWindowSeconds: 86_400,
            groupTitle: "Daily Routines"
        )
    }

    private func replaceRoutinesBucket(in buckets: inout [QuotaBucket], with bucket: QuotaBucket) {
        buckets.removeAll { $0.id == "daily_routines" }
        buckets.append(bucket)
    }

    /// Preferred Claude path. Every stored session is a candidate: the
    /// browser import and the in-app sign-in are kept separately, and one
    /// going stale must not hide the other. When all are turned away we
    /// re-import a fresh cookie from the browser once and retry, so the web
    /// path self-heals before the caller falls back to OAuth.
    private func fetchWithWebCookies(for account: AccountIdentity) async throws -> AccountQuota {
        let headers = storedWebCookieHeaders()
        guard !headers.isEmpty else { throw QuotaError.noCredential }
        for header in headers {
            do {
                return try await fetchWithWebCookiesOnce(for: account, cookieHeader: header)
            } catch QuotaError.needsLogin {
                continue
            }
        }
        let reimported = await reimportWebCookieOnStale()
        SafeLog.net("Claude stored web session(s) rejected (\(headers.count)); browser re-import \(reimported ? "found a session" : "found none")")
        guard reimported, let fresh = storedWebCookieHeaders().first, !headers.contains(fresh)
        else { throw QuotaError.needsLogin }
        return try await fetchWithWebCookiesOnce(for: account, cookieHeader: fresh)
    }

    private func fetchWithWebCookiesOnce(for account: AccountIdentity, cookieHeader: String) async throws -> AccountQuota {
        let organization = try await organizationID(cookieHeader: cookieHeader)
        var organizationID = organization.id

        var data: Data
        var response: URLResponse
        (data, response) = try await fetchWebUsage(organizationID: organization.id, cookieHeader: cookieHeader)
        if organization.fromCache, !isSuccessfulClaudeWebResponse(response) {
            organizationID = try await ClaudeOrganizationIDFetcher.fetch(cookieHeader: cookieHeader, session: session)
            (data, response) = try await fetchWebUsage(organizationID: organizationID, cookieHeader: cookieHeader)
        }
        try validateClaudeWebResponse(response)

        var buckets: [QuotaBucket]
        do {
            buckets = try ClaudeResponseParser.parse(data: data)
        } catch let qe as QuotaError {
            throw qe
        } catch {
            throw QuotaError.parseFailure(String(describing: error))
        }
        let resetObservedAt = Date()
        // Use the same session and the organization that actually returned usage,
        // including after a stale organization ID was replaced.
        let resolvedID = organizationID
        async let prepaid = prepaidObservation(organizationID: resolvedID, cookieHeader: cookieHeader)
        let webAccount = await webAccountInfo(organizationID: resolvedID, cookieHeader: cookieHeader)
        // Web path already has the cookie header in hand — pass it directly to
        // the routines fetcher to avoid a redundant keychain read.
        var routines = await ClaudeRoutinesFetcher.fetch(cookieHeader: cookieHeader, session: session)
        if routines == nil {
            routines = await ClaudeRoutinesFetcher.fetch(session: session)
        }
        if let routines {
            replaceRoutinesBucket(in: &buckets, with: routinesBucket(from: routines))
        }
        let (wallet, walletObservedAt) = await prepaid
        let extras = ClaudeResponseParser.parseExtraUsage(data: data, prepaid: wallet, prepaidObservedAt: walletObservedAt)

        var quota = AccountQuota(
            accountId: account.id,
            tool: .claude,
            buckets: buckets,
            plan: webAccount?.plan ?? account.plan,
            email: webAccount?.email ?? account.email,
            queriedAt: Date(),
            error: nil,
            providerExtras: extras,
            resetCredits: ClaudeResetCreditsParser.parse(data: data, buckets: buckets, now: resetObservedAt)
        )
        quota.bindAmountProviderID(resolvedID)
        return quota
    }

    /// Optional wallet lookup. A missing wallet, access error or timeout must
    /// never cause a login retry or discard the ordinary usage windows; the
    /// state says why there is no balance.
    private func prepaidObservation(organizationID: String, cookieHeader: String) async -> (PrepaidCredits, Date?) {
        let wallet = await prepaidCredits(organizationID: organizationID, cookieHeader: cookieHeader)
        if case .unread = wallet { return (wallet, nil) }
        return (wallet, Date())
    }

    private func prepaidCredits(organizationID: String, cookieHeader: String) async -> PrepaidCredits {
        guard let url = URL(string: "https://claude.ai/api/organizations/\(organizationID)/prepaid/credits")
        else { return .unread(.notRequested) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        configureClaudeWebHeaders(&request, cookieHeader: cookieHeader)
        return await Self.prepaidCredits(for: request, session: session)
    }

    static func prepaidCredits(for request: URLRequest, session: URLSession,
                               timeout: Double = 4) async -> PrepaidCredits {
        let result = await AsyncTimeout.run(seconds: timeout) { () -> PrepaidCredits in
            do {
                let (data, response) = try await HTTPResponseLimit.boundedData(from: session, for: request)
                guard let http = response as? HTTPURLResponse else { return .unread(.unrecognized) }
                guard http.statusCode == 200 else { return .unread(.http(http.statusCode)) }
                return ClaudeResponseParser.prepaidCredits(data: data)
            } catch is HTTPResponseLimit.BoundedError {
                return .unread(.unrecognized)
            } catch {
                return .unread((error as? URLError)?.code == .timedOut ? .timedOut : .network)
            }
        }
        guard case .completed(let credits) = result else { return .unread(.timedOut) }
        return credits
    }

    private func fetchWebUsage(organizationID: String, cookieHeader: String) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: usageEndpoint(organizationID: organizationID))
        request.httpMethod = "GET"
        configureClaudeWebHeaders(&request, cookieHeader: cookieHeader)
        request.timeoutInterval = 15

        do {
            return try await session.data(for: request)
        } catch {
            SafeLog.net("Claude web quota fetch failed: \(SafeLog.sanitize(error.localizedDescription))")
            throw mapURLError(error)
        }
    }

    private func organizationID(cookieHeader: String) async throws -> (id: String, fromCache: Bool) {
        if let cached = ClaudeWebCookieStore.readOrganizationID() {
            return (cached, true)
        }
        let fetched = try await ClaudeOrganizationIDFetcher.fetch(cookieHeader: cookieHeader, session: session)
        return (fetched, false)
    }

    /// `cedar_ember=1` asks for the usage-limit resets block
    /// (`ClaudeResetCreditsParser`); without it the key comes back `null`.
    /// claude.ai's own page also sends `skip_spend=1`, which is left off so
    /// the `extra_usage` spend fields this adapter reads stay in the payload.
    private func usageEndpoint(organizationID: String) -> URL {
        URL(string: "https://claude.ai/api/organizations/\(organizationID)/usage?cedar_ember=1")!
    }

    private func configureClaudeWebHeaders(_ request: inout URLRequest, cookieHeader: String) {
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        BrowserRequestHeaders.applySameOriginFetch(to: &request, referer: "https://claude.ai/")
    }

    private func webAccountInfo(organizationID: String?, cookieHeader: String) async -> (email: String?, plan: String?)? {
        guard let url = URL(string: "https://claude.ai/api/account") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        configureClaudeWebHeaders(&request, cookieHeader: cookieHeader)
        request.timeoutInterval = 15

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            guard let parsed = try? JSONDecoder().decode(ClaudeWebAccountResponse.self, from: data) else {
                return nil
            }
            let membership = Self.selectedMembership(parsed.memberships, organizationID: organizationID)
            let plan = ProviderPlanDisplay.claudeDisplayName(
                rateLimitTier: membership?.organization.rateLimitTier,
                billingType: membership?.organization.billingType
            )
            let email = parsed.emailAddress?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (email?.isEmpty == false ? email : nil, plan)
        } catch {
            return nil
        }
    }

    private static func selectedMembership(
        _ memberships: [ClaudeWebAccountResponse.Membership]?,
        organizationID: String?
    ) -> ClaudeWebAccountResponse.Membership? {
        guard let memberships, !memberships.isEmpty else { return nil }
        if let organizationID,
           let match = memberships.first(where: { $0.organization.uuid == organizationID }) {
            return match
        }
        return memberships.first
    }

    private func validateClaudeWebResponse(_ response: URLResponse) throws {
        guard !isSuccessfulClaudeWebResponse(response) else { return }
        let http = response as? HTTPURLResponse
        switch http?.statusCode {
        case .some(401), .some(403):
            throw QuotaError.needsLogin
        case .some(429):
            throw QuotaError.rateLimited
        case .some(let code) where code >= 500:
            throw QuotaError.network("server \(code)")
        case .some(let code):
            throw QuotaError.unknown("HTTP \(code)")
        case .none:
            throw QuotaError.unknown("non-http response")
        }
    }

    private func isSuccessfulClaudeWebResponse(_ response: URLResponse) -> Bool {
        let http = response as? HTTPURLResponse
        return http?.statusCode == 200 || http == nil
    }

    static func parseOrganizationID(data: Data) throws -> String {
        try ClaudeOrganizationIDFetcher.parse(data: data)
    }

    @Sendable
    private static func defaultResolver(_ source: CredentialSource, _ account: AccountIdentity) throws -> ClaudeCredential {
        switch source {
        case .oauthCLI:
            return try ClaudeCredentialReader.loadFromOAuth()
        case .cliDetected:
            return try ClaudeCredentialReader.loadFromCLI()
        case .webCookie, .apiToken, .browserCookie, .manualCookie, .localProbe, .notConfigured:
            guard account.source == .cliDetected || account.allowsCLIFallback else { throw QuotaError.noCredential }
            return try ClaudeCredentialReader.loadFromCLI()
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
                + (account.allowsWebFallback ? [.webCookie] : [])
                + (account.allowsOAuthFallback ? [.oauthCLI] : [])
        case .webCookie:
            raw = [.webCookie]
                + (account.allowsCLIFallback ? [.cliDetected] : [])
                + (account.allowsOAuthFallback ? [.oauthCLI] : [])
        case .apiToken, .browserCookie, .manualCookie, .localProbe, .notConfigured:
            raw = ClaudeSourcePlanner.resolve(mode: .auto)
        }
        var seen: Set<CredentialSource> = []
        return raw.filter { seen.insert($0).inserted }
    }

    private static func nextRoutineResetDate(now: Date = Date()) -> Date? {
        Calendar.current.nextDate(
            after: now,
            matching: DateComponents(hour: 0, minute: 0, second: 0),
            matchingPolicy: .nextTime
        )
    }
}

private struct ClaudeWebAccountResponse: Decodable {
    let emailAddress: String?
    let memberships: [Membership]?

    enum CodingKeys: String, CodingKey {
        case emailAddress = "email_address"
        case memberships
    }

    struct Membership: Decodable {
        let organization: Organization
    }

    struct Organization: Decodable {
        let uuid: String?
        let rateLimitTier: String?
        let billingType: String?

        enum CodingKeys: String, CodingKey {
            case uuid
            case rateLimitTier = "rate_limit_tier"
            case billingType = "billing_type"
        }
    }
}
