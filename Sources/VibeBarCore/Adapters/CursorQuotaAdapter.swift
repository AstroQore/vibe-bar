import Foundation

/// Cursor (cursor.com) usage adapter.
///
/// Automatic auth prefers Cursor.app's read-only local session, then falls
/// back to the existing browser/manual cookie slots. Both paths resolve to a
/// first-party cursor.com cookie; Vibe Bar never refreshes Cursor's token.
///
/// Four endpoints:
///
/// 1. `GET /api/usage-summary` — Pro / Business / Enterprise / Free.
/// 2. `GET /api/auth/me` — identity (email, plan).
/// 3. `POST /api/dashboard/get-sand-usage-status` — Grok Bot weekly quota.
/// 4. `GET /api/usage?user=<id>` — fallback for legacy "request
///    plan" accounts whose summary is partial.
///
/// Output:
/// - **Cursor Models / Monthly** — Cursor's first-party pool (Cursor Grok + Composer).
/// - **Other Models / Monthly** — named third-party models.
/// - **Grok Bot / Weekly** — Cursor's cloud-only Bot allowance.
///
/// Edge-case tests (`CursorParserEdgeCasesTests`) pin the four
/// shapes the plan called out: Pro fractional percent (no `× 100`),
/// Enterprise `overall` / pooled fallback, legacy request plan,
/// stale-cookie 401 → cache clear + needsLogin.
public struct CursorQuotaAdapter: QuotaAdapter {
    public let tool: ToolType = .cursor

    private let session: URLSession
    private let now: @Sendable () -> Date
    private let resolutionPlanProvider: (@Sendable (AccountIdentity, Date) -> CursorSessionResolutionPlan)?

    public static let cookieSpec = MiscCookieResolver.Spec(
        tool: .cursor,
        domains: ["cursor.com", "www.cursor.com", "cursor.sh", "authenticator.cursor.sh"],
        requiredNames: [
            "WorkosCursorSessionToken",
            "__Secure-next-auth.session-token",
            "next-auth.session-token",
            "wos-session",
            "__Secure-wos-session",
            "authjs.session-token",
            "__Secure-authjs.session-token"
        ]
    )

    private static let baseURL = URL(string: "https://cursor.com")!

    public init(
        session: URLSession = .shared,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.session = session
        self.now = now
        self.resolutionPlanProvider = nil
    }

    init(
        session: URLSession,
        now: @escaping @Sendable () -> Date,
        resolutionPlanProvider: @escaping @Sendable (AccountIdentity, Date) -> CursorSessionResolutionPlan
    ) {
        self.session = session
        self.now = now
        self.resolutionPlanProvider = resolutionPlanProvider
    }

    public func fetch(for account: AccountIdentity) async throws -> AccountQuota {
        let queriedAt = now()
        let plan = resolutionPlanProvider?(account, queriedAt)
            ?? CursorSessionResolver.plan(account: account, now: queriedAt)
        guard !plan.isEmpty else { throw plan.exhaustedError }

        if let preferred = plan.preferred {
            do {
                return try await fetchOneSlot(preferred, account: account, queriedAt: queriedAt)
            } catch let error as QuotaError {
                guard error.isCredentialState, !plan.fallbacks.isEmpty else { throw error }
            }
        }

        guard !plan.fallbacks.isEmpty else { throw plan.exhaustedError }
        let results = await MiscCookieAutoImporter.shared.gatherSlotResults(
            spec: CursorQuotaAdapter.cookieSpec,
            account: account,
            resolutions: plan.fallbacks
        ) { resolution in
            try await self.fetchOneSlot(resolution, account: account, queriedAt: queriedAt)
        }
        return MiscQuotaAggregator.aggregate(
            tool: .cursor,
            account: account,
            results: results,
            queriedAt: queriedAt
        )
    }

    private func fetchOneSlot(
        _ resolution: MiscCookieResolver.Resolution,
        account: AccountIdentity,
        queriedAt: Date
    ) async throws -> AccountQuota {
        let summaryData = try await get(path: "/api/usage-summary", cookieHeader: resolution.header)
        let summary = try CursorResponseParser.decodeUsageSummary(data: summaryData)

        async let userInfoFetch = try? get(path: "/api/auth/me", cookieHeader: resolution.header)
        async let grokBotFetch = try? post(path: "/api/dashboard/get-sand-usage-status", cookieHeader: resolution.header)
        let userInfoData = await userInfoFetch
        let userInfo = userInfoData.flatMap(CursorResponseParser.decodeUserInfo)
        let grokBotUsage = (await grokBotFetch).flatMap(CursorResponseParser.decodeGrokBotUsage)

        // Legacy request-plan fallback fires when usage-summary is
        // missing the plan block entirely. Codexbar gates the
        // additional /api/usage?user=<id> call on the same condition.
        var requestUsage: CursorRequestUsage?
        if summary.individualUsage?.plan == nil,
           let userId = userInfo?.sub ?? userInfo?.id {
            requestUsage = try? await fetchRequestUsage(userId: userId, cookieHeader: resolution.header)
        }

        let snapshot = CursorResponseParser.parseSummary(
            summary: summary,
            userInfo: userInfo,
            requestUsage: requestUsage,
            grokBotUsage: grokBotUsage,
            now: queriedAt
        )

        return AccountQuota(
            accountId: account.id,
            tool: .cursor,
            buckets: snapshot.buckets,
            plan: snapshot.planName,
            email: userInfo?.email ?? account.email,
            queriedAt: queriedAt,
            error: nil
        )
    }

    private func get(path: String, cookieHeader: String) async throws -> Data {
        var request = URLRequest(url: CursorQuotaAdapter.baseURL.appendingPathComponent(path))
        request.httpMethod = "GET"
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw QuotaError.network("Cursor network error: \(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw QuotaError.network("Cursor: invalid response object")
        }
        guard http.statusCode == 200 else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw QuotaError.needsLogin
            }
            if http.statusCode == 429 {
                throw QuotaError.rateLimited
            }
            throw QuotaError.network("Cursor \(path) returned HTTP \(http.statusCode).")
        }
        return data
    }

    private func post(path: String, cookieHeader: String) async throws -> Data {
        var request = URLRequest(url: CursorQuotaAdapter.baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://cursor.com", forHTTPHeaderField: "Origin")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw QuotaError.network("Cursor network error: \(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw QuotaError.network("Cursor: invalid response object")
        }
        guard http.statusCode == 200 else {
            if http.statusCode == 401 || http.statusCode == 403 { throw QuotaError.needsLogin }
            if http.statusCode == 429 { throw QuotaError.rateLimited }
            throw QuotaError.network("Cursor \(path) returned HTTP \(http.statusCode).")
        }
        return data
    }

    private func fetchRequestUsage(userId: String, cookieHeader: String) async throws -> CursorRequestUsage {
        var components = URLComponents(url: CursorQuotaAdapter.baseURL.appendingPathComponent("/api/usage"),
                                       resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "user", value: userId)]
        var request = URLRequest(url: components.url!)
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, _) = try await session.data(for: request)
        return try JSONDecoder().decode(CursorRequestUsage.self, from: data)
    }
}

// MARK: - Response parsing

enum CursorResponseParser {
    struct Snapshot {
        var buckets: [QuotaBucket]
        var planName: String?
    }

    static func decodeUsageSummary(data: Data) throws -> CursorUsageSummary {
        do {
            return try JSONDecoder().decode(CursorUsageSummary.self, from: data)
        } catch {
            throw QuotaError.parseFailure("Cursor usage-summary not parseable: \(error.localizedDescription)")
        }
    }

    static func decodeUserInfo(data: Data) -> CursorUserInfo? {
        try? JSONDecoder().decode(CursorUserInfo.self, from: data)
    }

    static func decodeGrokBotUsage(data: Data) -> CursorGrokBotUsage? {
        try? JSONDecoder().decode(CursorGrokBotUsage.self, from: data)
    }

    /// Parse the assembled response into bucket form. Pulled out to
    /// its own function so unit tests can drive every edge case
    /// without faking HTTP.
    static func parseSummary(
        summary: CursorUsageSummary,
        userInfo: CursorUserInfo?,
        requestUsage: CursorRequestUsage?,
        grokBotUsage: CursorGrokBotUsage? = nil,
        now: Date
    ) -> Snapshot {
        let plan = summary.individualUsage?.plan
        let overall = summary.individualUsage?.overall
        let pooled = summary.teamUsage?.pooled

        // Cursor's percent fields are already in percent units even
        // when fractional (0.36 means 0.36%, not 36%). The plan
        // explicitly pins this — we feed the values through
        // `clampPercent` and don't multiply by 100.
        let autoPct = clampPercent(plan?.autoPercentUsed)
        let apiPct = clampPercent(plan?.apiPercentUsed)

        // Dollar pools arrive in cents. An amount is attached only when it is
        // what the percentage was computed from: the provided and per-pool
        // percentages include allowances these figures leave out.
        func share(_ used: Int, of limit: Int, money: Bool) -> (percent: Double, amount: QuotaAmount?) {
            let scale = money ? 100.0 : 1
            return (
                clampPercent(Double(used) / Double(limit) * 100),
                QuotaAmount(used: Double(used) / scale, limit: Double(limit) / scale, currencyCode: money ? "USD" : nil,
                            unit: money ? .currency("USD") : .other, observedAt: now)
            )
        }
        let total: (percent: Double, amount: QuotaAmount?) = {
            if let provided = plan?.totalPercentUsed {
                return (clampPercent(provided), nil)
            }
            if let auto = autoPct, let api = apiPct {
                return (clampPercent((auto + api) / 2), nil)
            }
            if let api = apiPct { return (api, nil) }
            if let auto = autoPct { return (auto, nil) }
            if let limit = plan?.limit, limit > 0, let used = plan?.used {
                return share(used, of: limit, money: true)
            }
            if let used = overall?.used, let limit = overall?.limit, limit > 0 {
                return share(used, of: limit, money: true)
            }
            if let used = pooled?.used, let limit = pooled?.limit, limit > 0 {
                return share(used, of: limit, money: true)
            }
            // Legacy request plan: usage / max if present.
            if let req = requestUsage?.gpt4,
               let max = req.maxRequestUsage, max > 0 {
                let used = req.numRequestsTotal ?? req.numRequests ?? 0
                return share(used, of: max, money: false)
            }
            return (0, nil)
        }()

        let billingCycleStart = parseBillingCycleEnd(summary.billingCycleStart)
        let billingCycleEnd = parseBillingCycleEnd(summary.billingCycleEnd)
        let billingWindow = windowSeconds(start: billingCycleStart, end: billingCycleEnd)
        var buckets: [QuotaBucket] = []

        // An account on The X Subscription (since 2026-10-12) has one weekly
        // pool for Cursor models, shared with Grok Bot and the Grok apps,
        // plus prepaid credit for third-party models. `usage-summary` still
        // answers with the legacy monthly `plan` block for such an account
        // (a limit, zero used, a billing cycle), but Cursor's own help page
        // says the two monthly pools belong to legacy plans only, so they
        // are not read as quota. The pool itself is what the Grok Bot
        // status reports; it stays as the `grok_bot_weekly` bucket, because
        // Grok's own adapter runs on separate credentials and may be
        // unconfigured or signed into another account. The family card is
        // where the pool is shown once, when Grok's snapshot is at hand.
        let unified = isUnified(summary: summary, grokBotUsage: grokBotUsage)

        // Cursor renamed the old Auto/API lanes in August 2026. Preserve the
        // wire fields for compatibility, but use the product's current labels.
        if !unified, let auto = autoPct {
            buckets.append(QuotaBucket(
                id: "models",
                title: "Monthly",
                shortLabel: "Cursor",
                usedPercent: auto,
                resetAt: billingCycleEnd,
                rawWindowSeconds: billingWindow,
                groupTitle: "Cursor Models"
            ))
        }
        if !unified, let api = apiPct {
            buckets.append(QuotaBucket(
                id: "other_models",
                title: "Monthly",
                shortLabel: "Other",
                usedPercent: api,
                resetAt: billingCycleEnd,
                rawWindowSeconds: billingWindow,
                groupTitle: "Other Models"
            ))
        }

        // Older plan shapes expose one aggregate/request quota rather than the
        // two modern pools. Keep that usage visible under Cursor Models.
        if !unified, buckets.isEmpty {
            buckets.append(QuotaBucket(
                id: "models",
                title: "Monthly",
                shortLabel: "Cursor",
                usedPercent: total.percent,
                resetAt: billingCycleEnd,
                rawWindowSeconds: billingWindow,
                groupTitle: "Cursor Models",
                amount: total.amount
            ))
        }

        if let bot = grokBotUsage,
           let percent = bot.usagePercent,
           bot.hasNonZeroIncludedLimit != false {
            let resetAt = parseBillingCycleEnd(bot.nextResetTimestampUtc)
            buckets.append(QuotaBucket(
                id: "grok_bot_weekly",
                title: "Weekly",
                shortLabel: "Grok Bot",
                usedPercent: clampPercent(percent),
                resetAt: resetAt,
                // A week, by definition of the bucket. `currentPeriodStart`
                // is not the window's start — it moved with the last refresh,
                // so the span to the reset came out as three or four days,
                // and a lane shorter than a week is exactly what the reset
                // history leaves out. Grok Bot vanished from it as a result.
                rawWindowSeconds: 604_800,
                groupTitle: "Grok Bot"
            ))
        }

        let planName = displayPlanName(
            membershipType: summary.membershipType,
            requestUsage: requestUsage,
            unifiedPlanName: unified ? grokBotUsage?.cursorPlanName : nil
        )
        return Snapshot(buckets: buckets, planName: planName)
    }

    /// The Grok Bot status says so outright (`isUnified`); the membership
    /// type (`unified_ultra`, …) is the fallback when that call failed.
    static func isUnified(summary: CursorUsageSummary, grokBotUsage: CursorGrokBotUsage?) -> Bool {
        if let flag = grokBotUsage?.isUnified { return flag }
        return summary.membershipType?.lowercased().hasPrefix("unified_") ?? false
    }

    private static func clampPercent(_ value: Double?) -> Double? {
        guard let value else { return nil }
        return max(0, min(100, value))
    }

    private static func clampPercent(_ value: Double) -> Double {
        max(0, min(100, value))
    }

    private static func parseBillingCycleEnd(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFractional.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    private static func windowSeconds(start: Date?, end: Date?) -> Int? {
        guard let start, let end, end > start else { return nil }
        return Int(end.timeIntervalSince(start).rounded())
    }

    private static func displayPlanName(
        membershipType: String?,
        requestUsage: CursorRequestUsage?,
        unifiedPlanName: String? = nil
    ) -> String? {
        // The Grok Bot status names the X Subscription plan outright
        // (`cursorPlanName: Ultra`); it outranks a membership type that
        // still reads as a legacy seat during the switch.
        if let unifiedPlanName = unifiedPlanName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !unifiedPlanName.isEmpty {
            return "X " + unifiedPlanName.capitalized
        }
        if let raw = membershipType?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            // The X Subscription: `unified_<plan>`, sold under the X brand
            // like the Grok card's badge.
            if raw.lowercased().hasPrefix("unified_") {
                let tier = raw.dropFirst("unified_".count).replacingOccurrences(of: "_", with: " ")
                return tier.isEmpty ? "X Subscription" : "X " + tier.capitalized
            }
            switch raw.lowercased() {
            case "free":            return "Free"
            case "free_trial":      return "Free Trial"
            case "pro", "pro_student": return "Pro"
            case "pro_plus":        return "Pro+"
            case "ultra":           return "Ultra"
            case "hobby":           return "Hobby"
            case "express":         return "Start"
            case "team":            return "Team"
            case "business":        return "Business"
            case "enterprise":      return "Enterprise"
            default:                return raw.capitalized
            }
        }
        if requestUsage?.gpt4?.maxRequestUsage != nil {
            return "Legacy"
        }
        return nil
    }
}

// MARK: - Wire types

public struct CursorUsageSummary: Decodable, Sendable {
    public let individualUsage: CursorIndividualUsage?
    public let teamUsage: CursorTeamUsage?
    public let membershipType: String?
    public let billingCycleStart: String?
    public let billingCycleEnd: String?
}

public struct CursorIndividualUsage: Decodable, Sendable {
    public let plan: CursorPlanUsage?
    public let onDemand: CursorOnDemandUsage?
    public let overall: CursorPlanUsage?
}

public struct CursorPlanUsage: Decodable, Sendable {
    public let used: Int?
    public let limit: Int?
    public let autoPercentUsed: Double?
    public let apiPercentUsed: Double?
    public let totalPercentUsed: Double?
}

public struct CursorOnDemandUsage: Decodable, Sendable {
    public let used: Int?
    public let limit: Int?
}

public struct CursorTeamUsage: Decodable, Sendable {
    public let pooled: CursorPlanUsage?
    public let onDemand: CursorOnDemandUsage?
}

public struct CursorUserInfo: Decodable, Sendable {
    public let email: String?
    public let id: String?
    public let sub: String?
}

public struct CursorGrokBotUsage: Decodable, Sendable, Equatable {
    public let currentPeriodStart: String?
    public let nextResetTimestampUtc: String?
    public let usagePercent: Double?
    public let includedLimitZero: Bool?
    public let hasAvailableUsage: Bool?
    public let hasNonZeroIncludedLimit: Bool?
    /// True on The X Subscription: this weekly pool is the account's one
    /// pool, shared across Cursor, Grok Bot and the Grok apps.
    public let isUnified: Bool?
    /// The X Subscription plan as Cursor names it (`Ultra`).
    public let cursorPlanName: String?
    public let billingBrand: String?

    public init(
        currentPeriodStart: String? = nil,
        nextResetTimestampUtc: String? = nil,
        usagePercent: Double? = nil,
        includedLimitZero: Bool? = nil,
        hasAvailableUsage: Bool? = nil,
        hasNonZeroIncludedLimit: Bool? = nil,
        isUnified: Bool? = nil,
        cursorPlanName: String? = nil,
        billingBrand: String? = nil
    ) {
        self.currentPeriodStart = currentPeriodStart
        self.nextResetTimestampUtc = nextResetTimestampUtc
        self.usagePercent = usagePercent
        self.includedLimitZero = includedLimitZero
        self.hasAvailableUsage = hasAvailableUsage
        self.hasNonZeroIncludedLimit = hasNonZeroIncludedLimit
        self.isUnified = isUnified
        self.cursorPlanName = cursorPlanName
        self.billingBrand = billingBrand
    }
}

public struct CursorRequestUsage: Decodable, Sendable {
    public let gpt4: CursorRequestUsageEntry?

    enum CodingKeys: String, CodingKey {
        case gpt4 = "gpt-4"
    }
}

public struct CursorRequestUsageEntry: Decodable, Sendable {
    public let numRequests: Int?
    public let numRequestsTotal: Int?
    public let maxRequestUsage: Int?
}
