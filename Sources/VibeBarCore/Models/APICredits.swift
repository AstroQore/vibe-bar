import CryptoKit
import Foundation

/// A local API billing observation for one account, kept separately from
/// subscription balances and reset credits. This is not a sync DTO.
public struct APICredits: Codable, Hashable, Sendable {
    public enum Source: String, Codable, Hashable, Sendable {
        case officialAPI, consoleSession, manual
    }

    public let wallets: [APICreditWallet]
    public let source: Source
    public let topupURL: URL?

    package struct OrganizationCoverage: Codable, Hashable, Sendable {
        package let total: Int
        package let walletNumbers: [Int]
        package let denied: Int
        package let failed: Int
    }

    package let organizations: OrganizationCoverage?

    public init(wallets: [APICreditWallet], source: Source, topupURL: URL? = nil) {
        self.init(wallets: wallets, source: source, topupURL: topupURL, organizations: nil)
    }

    init(wallets: [APICreditWallet], source: Source, topupURL: URL? = nil, organizations: OrganizationCoverage?) {
        self.wallets = wallets
        self.source = source
        self.topupURL = topupURL
        self.organizations = organizations
    }

    public var hasAmounts: Bool { hasAmounts(at: Date()) }

    public func hasAmounts(at now: Date) -> Bool {
        wallets.contains { $0.total != nil || $0.grants.contains { $0.isVisible(at: now) } }
    }

    public func nextExpiry(at now: Date) -> Date? {
        wallets.compactMap { wallet in
            let expiries = wallet.grants.compactMap { grant in
                grant.state(at: now) == .available ? grant.expiresAt : nil
            }
            return (expiries + [wallet.reportedNextExpiry].compactMap { $0 }).filter { $0 > now }.min()
        }.min()
    }
}

public struct APICreditWallet: Codable, Hashable, Sendable {
    /// Uppercase ISO 4217 currency code, or the provider's own "credits" unit.
    public let unit: String
    public let observedAt: Date
    public let total: Decimal?
    public let toppedUp: Decimal?
    public let granted: Decimal?
    public let grants: [APICreditGrant]
    public let reportedNextExpiry: Date?
    public let spend: APICreditSpend?
    /// Usage across the reported grant history, when the provider supplies it.
    public let used: Decimal?

    public init(
        unit: String, observedAt: Date, total: Decimal? = nil, toppedUp: Decimal? = nil,
        granted: Decimal? = nil, grants: [APICreditGrant] = [], reportedNextExpiry: Date? = nil,
        spend: APICreditSpend? = nil, used: Decimal? = nil
    ) {
        self.unit = unit
        self.observedAt = observedAt
        self.total = total
        self.toppedUp = toppedUp
        self.granted = granted
        self.grants = grants
        self.reportedNextExpiry = reportedNextExpiry
        self.spend = spend
        self.used = used
    }

    /// Future wire writers also apply their own bounds.
    public static func exactMicros(_ amount: Decimal) -> Int64? {
        var amount = amount
        var scaled = Decimal()
        guard NSDecimalMultiplyByPowerOf10(&scaled, &amount, 6, .plain) == .noError,
              scaled >= Decimal(Int64.min), scaled <= Decimal(Int64.max) else { return nil }
        let integer = NSDecimalNumber(decimal: scaled).int64Value
        return Decimal(integer) == scaled ? integer : nil
    }
}

public struct APICreditGrant: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case subscriptionGrant = "subscription_grant"
        case promotional, purchased, monthly, other
    }

    public enum State: String, Codable, Hashable, Sendable {
        case available, pending, expired
        case usedUp = "used_up"
    }

    /// A local digest of a provider-scoped stable ID. The raw ID is discarded.
    public let id: String
    /// Older caches and reads with positional fallback IDs have no stable history key.
    let hasStableID: Bool?
    public let kind: Kind
    public let state: State
    public let name: String?
    public let remaining: Decimal
    public let limit: Decimal?
    public let issuedAt: Date?
    public let startsAt: Date?
    public let expiresAt: Date?
    public let scope: String?

    public init(
        provider: ToolType, providerID: String, kind: Kind, state: State,
        name: String? = nil, remaining: Decimal, limit: Decimal? = nil,
        issuedAt: Date? = nil, startsAt: Date? = nil, expiresAt: Date? = nil, scope: String? = nil
    ) {
        self.init(
            namespace: provider.rawValue, providerID: providerID, kind: kind, state: state,
            name: name, remaining: remaining, limit: limit, issuedAt: issuedAt,
            startsAt: startsAt, expiresAt: expiresAt, scope: scope
        )
    }

    init(
        namespace: String, providerID: String, kind: Kind, state: State, hasStableID: Bool = true,
        name: String? = nil, remaining: Decimal, limit: Decimal? = nil,
        issuedAt: Date? = nil, startsAt: Date? = nil, expiresAt: Date? = nil, scope: String? = nil
    ) {
        self.id = SHA256.hash(data: Data((namespace + ":" + providerID).utf8))
            .map { String(format: "%02x", $0) }.joined()
        self.hasStableID = hasStableID
        self.kind = kind
        self.state = state
        self.name = VisibleSecretRedactor.dropIfSensitive(name)
        self.remaining = remaining
        self.limit = limit
        self.issuedAt = issuedAt
        self.startsAt = startsAt
        self.expiresAt = expiresAt
        self.scope = VisibleSecretRedactor.dropIfSensitive(scope)
    }

    func isVisible(at now: Date) -> Bool {
        let state = state(at: now)
        return state == .available || state == .pending
    }

    public func state(at now: Date) -> State {
        if state == .expired || expiresAt.map({ $0 <= now }) == true { return .expired }
        if state == .usedUp { return .usedUp }
        if let startsAt, startsAt > now { return .pending }
        if state == .pending, startsAt == nil { return .pending }
        return remaining > 0 ? .available : .usedUp
    }
}

/// Spend for the current month, which can be read separately from the wallet.
public struct APICreditSpend: Codable, Hashable, Sendable {
    public let used: Decimal
    public let limit: Decimal?
    public let observedAt: Date
    /// Provider-reported start of the spend period, if present.
    public let periodStart: Date?

    public init(used: Decimal, limit: Decimal? = nil, observedAt: Date, periodStart: Date? = nil) {
        self.used = used
        self.limit = limit
        self.observedAt = observedAt
        self.periodStart = periodStart
    }
}

extension APICreditGrant.Kind {
    package var localizedTitle: String {
        switch self {
        case .promotional: L10n.Quota.Grant.promotional
        case .subscriptionGrant: L10n.Quota.Grant.subscription
        case .purchased: L10n.Quota.Grant.purchased
        case .monthly: L10n.Quota.Grant.monthly
        case .other: L10n.Quota.Grant.other
        }
    }
}
