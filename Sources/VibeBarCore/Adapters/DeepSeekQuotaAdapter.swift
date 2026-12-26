import Foundation

public struct DeepSeekQuotaAdapter: QuotaAdapter {
    public let tool: ToolType = .deepSeek
    private let reader: DeepSeekCreditReader

    public init() { reader = DeepSeekCreditReader() }

    init(reader: DeepSeekCreditReader) { self.reader = reader }

    public func fetch(for account: AccountIdentity) async throws -> AccountQuota {
        let instanceID = AccountStore.miscInstanceID(fromAccountID: account.id, fallbackTool: tool)
        switch await reader.readCredits(using: instanceID) {
        case let .success(credits):
            guard let observedAt = credits.wallets.first?.observedAt else {
                throw QuotaError.parseFailure("")
            }
            return AccountQuota(
                accountId: account.id, tool: tool, buckets: [], plan: account.plan,
                email: account.email, queriedAt: observedAt,
                providerExtras: ProviderExtras(tool: tool, updatedAt: observedAt, apiCredits: credits)
            )
        case .failure(.noCredential), .failure(.vaultUnavailable), .failure(.browserUnavailable):
            throw QuotaError.noCredential
        case .failure(.denied), .failure(.sessionExpired), .failure(.browserSignInNeeded), .failure(.requiresConsoleSession):
            throw QuotaError.credentialRejected("")
        case .failure(.decodingFailed):
            throw QuotaError.parseFailure("")
        case .failure(.temporarilyUnavailable):
            throw QuotaError.network("")
        case let .failure(.accessProtection(status)):
            throw QuotaError.accessProtection(status)
        case let .failure(.httpStatus(status)):
            throw QuotaError.httpStatus(status)
        case .failure(.rateLimited):
            throw QuotaError.rateLimited
        case let .failure(.exitRegionBlocked(country, allowed)):
            throw QuotaError.exitRegionBlocked(country: country, allowed: allowed)
        }
    }
}

struct DeepSeekCreditReader: APICreditReader {
    typealias CredentialHandle = String
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let endpoint = URL(string: "https://api.deepseek.com/user/balance")!
    private static let topupURL = URL(string: "https://platform.deepseek.com/top_up")!
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }()

    private let resolveKey: @Sendable (String) -> String?
    private let send: Transport

    init(
        resolveKey: @escaping @Sendable (String) -> String? = { instanceID in
            MiscCredentialStore.readString(tool: .deepSeek, kind: .apiKey, instanceID: instanceID)
        },
        send: @escaping Transport = { request in try await session.data(for: request) }
    ) {
        self.resolveKey = resolveKey
        self.send = send
    }

    func readCredits(using credential: String) async -> Result<APICredits, APICreditReadFailure> {
        guard let key = resolveKey(credential)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else { return .failure(.noCredential) }
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await send(request)
            guard let http = response as? HTTPURLResponse else { return .failure(.temporarilyUnavailable) }
            switch http.statusCode {
            case 200:
                return Self.parse(data, observedAt: Date())
            case 401, 403:
                return .failure(.denied)
            case 429:
                return .failure(.rateLimited)
            default:
                return .failure(.temporarilyUnavailable)
            }
        } catch {
            return .failure(.temporarilyUnavailable)
        }
    }

    static func parse(_ data: Data, observedAt: Date) -> Result<APICredits, APICreditReadFailure> {
        guard let response = try? JSONDecoder().decode(BalanceResponse.self, from: data),
              !response.balanceInfos.isEmpty else { return .failure(.decodingFailed) }
        // is_available describes whether inference can run. A false value
        // still carries a valid wallet observation, often with a zero total.
        var wallets: [APICreditWallet] = []
        var seenUnits = Set<String>()
        for info in response.balanceInfos {
            guard info.currency.utf8.count == 3,
                  info.currency.utf8.allSatisfy({ (65...90).contains($0) }),
                  seenUnits.insert(info.currency).inserted,
                  let total = parseAmount(info.totalBalance),
                  let granted = parseAmount(info.grantedBalance),
                  let toppedUp = parseAmount(info.toppedUpBalance)
            else { return .failure(.decodingFailed) }
            wallets.append(APICreditWallet(
                unit: info.currency, observedAt: observedAt, total: total, toppedUp: toppedUp, granted: granted
            ))
        }
        return .success(APICredits(wallets: wallets, source: .officialAPI, topupURL: topupURL))
    }

    private static func parseAmount(_ value: String) -> Decimal? {
        // Decimal(string:) accepts numeric prefixes, so validate the entire
        // token first. Bound the digits to Decimal's exact precision.
        guard value.utf8.count <= 40,
              value.range(of: #"\A-?[0-9]+(?:\.[0-9]+)?\z"#, options: .regularExpression) != nil,
              value.utf8.filter({ (48...57).contains($0) }).count <= 38
        else { return nil }
        return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))
    }

    private struct BalanceResponse: Decodable {
        let isAvailable: Bool
        let balanceInfos: [BalanceInfo]

        enum CodingKeys: String, CodingKey {
            case isAvailable = "is_available"
            case balanceInfos = "balance_infos"
        }
    }

    private struct BalanceInfo: Decodable {
        let currency: String
        let totalBalance: String
        let grantedBalance: String
        let toppedUpBalance: String

        enum CodingKeys: String, CodingKey {
            case currency
            case totalBalance = "total_balance"
            case grantedBalance = "granted_balance"
            case toppedUpBalance = "topped_up_balance"
        }
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
