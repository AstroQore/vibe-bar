import Foundation

public struct TypeSafeQuotaAdapter: QuotaAdapter {
    public let tool: ToolType = .typeSafe

    public static let cookieSpec = MiscCookieResolver.Spec(
        tool: .typeSafe,
        domains: ["console.typesafe.ai", "typesafe.ai"],
        requiredNames: [],
        requestURL: TypeSafeConsoleCreditReader.endpoint
    )

    private let reader: TypeSafeConsoleCreditReader

    public init() { self.init(reader: TypeSafeConsoleCreditReader()) }

    init(reader: TypeSafeConsoleCreditReader) { self.reader = reader }

    public func fetch(for account: AccountIdentity) async throws -> AccountQuota {
        let resolutions = MiscCookieResolver.resolveAll(for: Self.cookieSpec, account: account)
        let results = await MiscCookieAutoImporter.shared.gatherSlotResults(
            spec: Self.cookieSpec, account: account, resolutions: resolutions,
            retryFailure: { $0.isCredentialState }
        ) { resolution in
            try await fetch(cookie: resolution.header, for: account, slotID: resolution.slotID)
        }
        return MiscQuotaAggregator.aggregate(tool: tool, account: account, results: results, queriedAt: Date())
    }

    func fetch(cookie: String, for account: AccountIdentity, slotID: UUID? = nil) async throws -> AccountQuota {
        let namespace = "typesafe-console:" + account.id + ":" + (slotID?.uuidString ?? "default")
        switch await reader.readCredits(using: cookie, namespace: namespace) {
        case let .success(credits):
            guard let observedAt = credits.wallets.first?.observedAt else { throw QuotaError.parseFailure("") }
            return AccountQuota(
                accountId: account.id, tool: tool, buckets: [], plan: account.plan,
                email: account.email, queriedAt: observedAt,
                providerExtras: ProviderExtras(tool: tool, updatedAt: observedAt, apiCredits: credits)
            )
        case .failure(.noCredential), .failure(.vaultUnavailable), .failure(.browserUnavailable):
            throw QuotaError.noCredential
        case .failure(.denied), .failure(.sessionExpired), .failure(.browserSignInNeeded), .failure(.requiresConsoleSession):
            throw QuotaError.needsLogin
        case .failure(.decodingFailed):
            throw QuotaError.parseFailure("")
        case .failure(.temporarilyUnavailable):
            throw QuotaError.network("")
        case .failure(.rateLimited):
            throw QuotaError.rateLimited
        case let .failure(.accessProtection(status)):
            throw QuotaError.accessProtection(status)
        case let .failure(.httpStatus(status)):
            throw QuotaError.httpStatus(status)
        case let .failure(.exitRegionBlocked(country, allowed)):
            throw QuotaError.exitRegionBlocked(country: country, allowed: allowed)
        }
    }
}
