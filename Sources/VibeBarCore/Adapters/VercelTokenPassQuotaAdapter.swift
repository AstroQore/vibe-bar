import Foundation

/// The team's Token Pass grant is separate from the ordinary AI Gateway balance.
public struct TokenPassCredit: Codable, Hashable, Sendable {
    public let remainingUSD: Double?
    public let resetAt: Date?
}

/// https://vercel.com/docs/ai-gateway/sdks-and-apis/rest-api
public struct VercelTokenPassQuotaAdapter: QuotaAdapter {
    public let tool: ToolType = .vercelTokenPass
    private static let endpoint = URL(string: "https://ai-gateway.vercel.sh/v1/credits")!
    private let session: URLSession
    private let keyForInstance: @Sendable (String) -> String?

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        self.init(session: URLSession(configuration: config, delegate: RemoteNoRedirectDelegate(), delegateQueue: nil),
                  keyForInstance: { Self.storedKey($0) })
    }

    init(session: URLSession, keyForInstance: @escaping @Sendable (String) -> String?) {
        self.session = session
        self.keyForInstance = keyForInstance
    }

    static func storedKey(_ instanceID: String) -> String? {
        MiscCredentialStore.readString(tool: .vercelTokenPass, kind: .apiKey, instanceID: instanceID)
    }

    public func fetch(for account: AccountIdentity) async throws -> AccountQuota {
        try Task.checkCancellation()
        let instance = AccountStore.miscInstanceID(fromAccountID: account.id, fallbackTool: tool)
        guard account.tool == tool,
              instance == tool.rawValue || instance.hasPrefix(tool.rawValue + "-"),
              account.id == AccountStore.miscAccountId(forInstanceID: instance),
              let key = keyForInstance(instance)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else { throw QuotaError.noCredential }
        guard key.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw QuotaError.credentialRejected("")
        }
        var request = URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            throw QuotaError.network("")
        }
        guard let http = response as? HTTPURLResponse else { throw QuotaError.network("") }
        switch http.statusCode {
        case 200: return try Self.parse(data, account: account, now: Date())
        case 401, 403: throw QuotaError.credentialRejected(L10n.Error.credentialRejected + " · Vercel AI Gateway")
        case 429: throw QuotaError.rateLimited
        default: throw QuotaError.network("HTTP \(http.statusCode)")
        }
    }

    private struct Amount: Decodable {
        let value: Double
        init(from decoder: Decoder) throws {
            let box = try decoder.singleValueContainer()
            let number = (try? box.decode(Double.self)) ?? (try? box.decode(String.self)).flatMap(Double.init)
            guard let number, number.isFinite, number >= 0 else { throw QuotaError.parseFailure("") }
            value = number
        }
    }

    private struct Pass: Decodable {
        let granted: Amount?
        let remaining: Amount?
        let resetsAt: Date?
        let window: Window?
        struct Window: Decodable {
            let limit: Amount
            let used: Amount
            let resetsAt: Date?
        }
    }

    static func parse(_ data: Data, account: AccountIdentity, now: Date) throws -> AccountQuota {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let raw = try decoder.singleValueContainer().decode(String.self)
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let date = fractional.date(from: raw) ?? ISO8601DateFormatter().date(from: raw) else {
                throw QuotaError.parseFailure("")
            }
            return date
        }
        struct Envelope: Decodable { let tokenPass: Pass? }
        guard let root = try? decoder.decode(Envelope.self, from: data) else { throw QuotaError.parseFailure("") }
        guard let pass = root.tokenPass else {
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], json["token_pass"] is NSNull {
                throw QuotaError.parseFailure("No active Vercel Token Pass for this team.")
            }
            throw QuotaError.parseFailure("")
        }
        let remaining = pass.remaining?.value
        var buckets: [QuotaBucket] = []
        if let window = pass.window {
            let limit = window.limit.value
            guard limit > 0, (limit * 5).isFinite else { throw QuotaError.parseFailure("") }
            buckets.append(QuotaBucket(id: "vercel.fiveHour", title: "5 Hours", shortLabel: "5h",
                usedPercent: min(1, window.used.value / limit) * 100, resetAt: window.resetsAt,
                rawWindowSeconds: 18_000, notStarted: window.used.value == 0 && window.resetsAt == nil,
                amount: QuotaAmount(used: window.used.value, limit: limit, currencyCode: "USD",
                                    unit: .currency("USD"), observedAt: now)))
        }
        // Current API responses carry the actual monthly grant. Earlier
        // responses expose only the documented 20% five-hour cap.
        let grant = pass.granted?.value ?? pass.window.map { $0.limit.value * 5 }
        if let grant, grant > 0, let remaining, remaining <= grant {
            buckets.append(QuotaBucket(id: "vercel.monthly", title: "Monthly", shortLabel: "Month",
                usedPercent: (1 - remaining / grant) * 100, resetAt: pass.resetsAt,
                amount: QuotaAmount(remaining: remaining, limit: grant, currencyCode: "USD",
                                    unit: .currency("USD"), observedAt: now, isProviderReading: pass.granted != nil)))
        }
        guard !buckets.isEmpty || remaining != nil else { throw QuotaError.parseFailure("") }
        let credit = TokenPassCredit(remainingUSD: remaining, resetAt: pass.resetsAt)
        return AccountQuota(accountId: account.id, tool: .vercelTokenPass, buckets: buckets,
            queriedAt: now, error: nil, providerExtras: ProviderExtras(tool: .vercelTokenPass,
            updatedAt: now, tokenPass: credit))
    }
}
