import CoreFoundation
import Foundation

/// The browser access level belongs to the initiating user action.
public struct ConsoleBrowserCreditAccess: Sendable {
    let allowKeychainPrompt: Bool

    public init(allowKeychainPrompt: Bool = false) {
        self.allowKeychainPrompt = allowKeychainPrompt
    }
}

private func readBrowserCredits(
    candidates: [ConsoleCreditBrowserSession.CandidateBatch],
    read: (String) async throws(APICreditReadFailure) -> APICredits
) async -> ConsoleCreditObservation {
    var attempted: Set<String> = []
    var storeUnavailable = false
    for load in candidates {
        if Task.isCancelled { break }
        let headers: [String]
        do {
            headers = try load()
        } catch {
            storeUnavailable = true
            continue
        }
        for header in headers where attempted.insert(header).inserted {
            if Task.isCancelled { break }
            do {
                let credits = try await read(header)
                return ConsoleCreditObservation(result: .success(credits), session: .identified(header.hashValue))
            } catch .sessionExpired {
                continue
            } catch {
                return ConsoleCreditObservation(result: .failure(error), session: .identified(header.hashValue))
            }
        }
    }
    let failure: APICreditReadFailure
    if storeUnavailable {
        failure = .browserUnavailable
    } else {
        failure = attempted.isEmpty ? .noCredential : .sessionExpired
    }
    return ConsoleCreditObservation(result: .failure(failure), session: .unknown)
}

public struct AnthropicConsoleCreditReader: APICreditReader {
    private static let organizationsURL = URL(string: "https://platform.claude.com/api/organizations")!
    private let http: ConsoleCreditHTTP
    private let resolve: @Sendable (ConsoleBrowserCreditAccess) -> [ConsoleCreditBrowserSession.CandidateBatch]

    public init() {
        self.init(http: ConsoleCreditHTTP()) {
            ConsoleCreditBrowserSession.anthropic.candidates(allowKeychainPrompt: $0.allowKeychainPrompt)
        }
    }

    init(http: ConsoleCreditHTTP, resolve: @escaping @Sendable (ConsoleBrowserCreditAccess) -> [ConsoleCreditBrowserSession.CandidateBatch]) {
        self.http = http
        self.resolve = resolve
    }

    public func readCredits(using credential: ConsoleBrowserCreditAccess) async -> Result<APICredits, APICreditReadFailure> {
        await readObservation(using: credential).result
    }

    package func readObservation(using credential: ConsoleBrowserCreditAccess) async -> ConsoleCreditObservation {
        await readBrowserCredits(candidates: resolve(credential), read: readOrganizations)
    }

    private func readOrganizations(cookie: String) async throws(APICreditReadFailure) -> APICredits {
        let headers = ["Cookie": cookie]
        let organizations = try await http.get(Self.organizationsURL, provider: .anthropic, headers: headers, parse: Self.parseOrganizations)
        var wallets: [APICreditWallet] = []
        var walletNumbers: [Int] = []
        var denied = 0
        var failures: [APICreditReadFailure] = []
        let observedAt = Date()
        for (index, organization) in organizations.enumerated() {
            if Task.isCancelled { throw .temporarilyUnavailable }
            let url = Self.organizationsURL.appending(path: organization.uuidString.lowercased())
                .appending(path: "prepaid/credits")
            do {
                let wallet = try await http.get(url, provider: .anthropic, headers: headers) { data throws(APICreditReadFailure) in
                    try Self.parseWallet(data, observedAt: observedAt, namespace: "anthropic-console:" + organization.uuidString)
                }
                wallets.append(wallet)
                walletNumbers.append(index + 1)
            } catch .sessionExpired {
                throw .sessionExpired
            } catch .denied {
                denied += 1
            } catch {
                failures.append(error)
            }
        }
        if wallets.isEmpty, !organizations.isEmpty { throw failures.first ?? .denied }
        return APICredits(
            wallets: wallets, source: .consoleSession,
            organizations: .init(total: organizations.count, walletNumbers: walletNumbers,
                                 denied: denied, failed: failures.count)
        )
    }

    static func parseOrganizations(_ data: Data) throws(APICreditReadFailure) -> [UUID] {
        guard let objects = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else {
            throw .decodingFailed
        }
        var seen: Set<UUID> = []
        var organizations: [UUID] = []
        for item in objects {
            guard let object = item as? CreditJSON else { throw .decodingFailed }
            if let capabilities = object["capabilities"] as? [String], !capabilities.contains("api") {
                continue
            }
            guard let raw = object["uuid"] as? String, let uuid = UUID(uuidString: raw) else {
                throw .decodingFailed
            }
            if seen.insert(uuid).inserted { organizations.append(uuid) }
        }
        return organizations
    }

    static func parseWallet(
        _ data: Data, observedAt: Date, namespace: String = "anthropic-console"
    ) throws(APICreditReadFailure) -> APICreditWallet {
        let object = try CreditJSON.decodeCreditObject(data)
        let balance = object["balance"] as? CreditJSON
        let money = balance?["money"] as? CreditJSON
        let credits = balance?["credits"] as? CreditJSON
        let currency = object.nonNull("currency") ?? money?.nonNull("currency")
        guard currency == nil || (currency as? String) == "USD" else { throw .decodingFailed }

        let exponent = credits?.nonNull("exponent") ?? money?.nonNull("exponent")
        let total = minorAmount(object.amount("amount") ?? money?.amount("amount_minor"), exponent: exponent)
        let grants = tranches(in: object, key: "promo_tranches", kind: .promotional, namespace: namespace, exponent: exponent, at: observedAt)
            + tranches(in: object, key: "tranches", kind: .purchased, namespace: namespace, exponent: exponent, at: observedAt)
        guard total != nil || !grants.isEmpty else { throw .decodingFailed }
        return APICreditWallet(
            unit: "USD", observedAt: observedAt, total: total, grants: grants,
            reportedNextExpiry: object.creditDate("next_expires_at")
        )
    }

    private static func tranches(
        in object: CreditJSON, key: String, kind: APICreditGrant.Kind, namespace: String, exponent: Any?, at observedAt: Date
    ) -> [APICreditGrant] {
        object.creditObjects(key).enumerated().compactMap { index, tranche in
            let remainingMoney = (tranche["remaining"] as? CreditJSON)?["money"] as? CreditJSON
            let currency = tranche.nonNull("currency") ?? remainingMoney?.nonNull("currency")
            guard currency == nil || (currency as? String) == "USD",
                  let remaining = minorAmount(
                    tranche.amount("remaining_amount_minor_units") ?? remainingMoney?.amount("amount_minor"),
                    exponent: remainingMoney?.nonNull("exponent") ?? exponent
                  ) else { return nil }
            let grantedMoney = (tranche["granted"] as? CreditJSON)?["money"] as? CreditJSON
            let grantedCurrency = grantedMoney?.nonNull("currency")
            let limit = grantedCurrency == nil || (grantedCurrency as? String) == "USD"
                ? minorAmount(
                    tranche.amount("granted_amount_minor_units") ?? grantedMoney?.amount("amount_minor"),
                    exponent: grantedMoney?.nonNull("exponent") ?? exponent
                )
                : nil
            return tranche.grant(
                namespace: namespace, fallbackID: "\(key):\(index)", kind: kind,
                remaining: remaining, limit: limit, expiresAt: tranche.creditDate("expires_at"),
                observedAt: observedAt, issuedAt: tranche.creditDate("granted_at")
            )
        }
    }

    private static func minorAmount(_ amount: Decimal?, exponent: Any?) -> Decimal? {
        guard var amount else { return nil }
        var shift: Int16 = 2
        if let exponent, !(exponent is NSNull) {
            guard let parsed = CreditJSON.decimal(exponent),
                  let integer = Int16(NSDecimalNumber(decimal: parsed).stringValue),
                  (0...4).contains(integer) else { return nil }
            shift = integer
        }
        var scaled = Decimal()
        return NSDecimalMultiplyByPowerOf10(&scaled, &amount, -shift, .plain) == .noError ? scaled : nil
    }
}

public struct TypeSafeConsoleCreditReader: APICreditReader {
    static let endpoint = URL(string: "https://console.typesafe.ai/api/billing/overview")!
    private let http: ConsoleCreditHTTP
    public init() { self.init(http: ConsoleCreditHTTP()) }

    init(http: ConsoleCreditHTTP) { self.http = http }

    public func readCredits(using credential: String) async -> Result<APICredits, APICreditReadFailure> {
        await readCredits(using: credential, namespace: "typesafe-console")
    }

    func readCredits(using credential: String, namespace: String) async -> Result<APICredits, APICreditReadFailure> {
        guard let header = TypeSafeQuotaAdapter.cookieSpec.minimizedHeader(from: credential) else {
            return .failure(.noCredential)
        }
        do throws(APICreditReadFailure) {
            return .success(try await readOverview(cookie: header, namespace: namespace))
        } catch {
            return .failure(error)
        }
    }

    private func readOverview(cookie: String, namespace: String) async throws(APICreditReadFailure) -> APICredits {
        try await http.get(
            Self.endpoint, provider: .typeSafe, headers: ["Cookie": cookie, "Origin": "https://console.typesafe.ai"],
            referer: "https://console.typesafe.ai/billing"
        ) { data throws(APICreditReadFailure) in
            try Self.parse(data, observedAt: Date(), namespace: namespace)
        }
    }

    static func parse(
        _ data: Data, observedAt: Date, namespace: String = "typesafe-console"
    ) throws(APICreditReadFailure) -> APICredits {
        let object = try CreditJSON.decodeCreditObject(data)
        guard let billing = object["billing"] as? CreditJSON else { throw .decodingFailed }
        let total = billing.amount("balance")
        let grants = billing.creditObjects("credits").enumerated().compactMap { index, credit -> APICreditGrant? in
            guard let remaining = credit.amount("remaining") else { return nil }
            return credit.grant(
                namespace: namespace, fallbackID: String(index), kind: credit.typeSafeGrantKind, remaining: remaining,
                limit: credit.amount("amount"), expiresAt: credit.creditDate("expiresAt"), observedAt: observedAt,
                issuedAt: credit.creditDate("createdAt")
            )
        }
        guard total != nil || !grants.isEmpty else { throw .decodingFailed }
        return APICredits(
            wallets: [APICreditWallet(unit: "USD", observedAt: observedAt, total: total, grants: grants)],
            source: .consoleSession
        )
    }
}

/// Accepts an already obtained Platform session bearer. The ChatGPT web
/// cookie importer does not supply this credential.
public struct OpenAIConsoleCreditReader: APICreditReader {
    private static let endpoint = URL(string: "https://api.openai.com/v1/dashboard/billing/credit_grants")!
    private let http: ConsoleCreditHTTP

    public init() { self.init(http: ConsoleCreditHTTP()) }

    init(http: ConsoleCreditHTTP) { self.http = http }

    public func readCredits(using credential: String) async -> Result<APICredits, APICreditReadFailure> {
        do throws(APICreditReadFailure) {
            let token = try OpenAIConsoleCredentialStore.validatedToken(credential)
            let credits = try await http.get(
                Self.endpoint, provider: .openAI, headers: ["Authorization": "Bearer \(token)"]
            ) { data throws(APICreditReadFailure) in
                try Self.parse(data, observedAt: Date())
            }
            return .success(credits)
        } catch {
            return .failure(error)
        }
    }

    package func readStoredObservation(
        readCredential: () throws -> String = OpenAIConsoleCredentialStore.read
    ) async -> ConsoleCreditObservation {
        do {
            let token = try readCredential()
            let result = await readCredits(using: token)
            return ConsoleCreditObservation(result: result, session: .identified(token.hashValue))
        } catch KeychainStore.KeychainError.itemNotFound {
            return ConsoleCreditObservation(result: .failure(.noCredential), session: .removed)
        } catch {
            return ConsoleCreditObservation(result: .failure(.vaultUnavailable), session: .unknown)
        }
    }

    static func parse(_ data: Data, observedAt: Date) throws(APICreditReadFailure) -> APICredits {
        let object = try CreditJSON.decodeCreditObject(data)
        let total = object.amount("total_available")
        let granted = object.amount("total_granted")
        let used = object.amount("total_used")
        let list = (object["grants"] as? CreditJSON)?.creditObjects("data") ?? object.creditObjects("grants")
        let grants = list.enumerated().compactMap { index, grant -> APICreditGrant? in
            let limit = grant.amount("grant_amount")
            let remaining = grant.amount("remaining_amount") ?? limit.flatMap { amount in
                grant.amount("used_amount").map { max(0, amount - $0) }
            }
            guard let remaining else { return nil }
            return grant.grant(
                namespace: "openai-console", fallbackID: String(index), kind: grant.grantKind, remaining: remaining,
                limit: limit, expiresAt: grant.creditDate("expires_at"), observedAt: observedAt,
                startsAt: grant.creditDate("effective_at")
            )
        }
        guard total != nil || granted != nil || used != nil || !grants.isEmpty else { throw .decodingFailed }
        return APICredits(
            wallets: [APICreditWallet(
                unit: "USD", observedAt: observedAt, total: total, granted: granted, grants: grants, used: used
            )],
            source: .consoleSession
        )
    }
}

private typealias CreditJSON = [String: Any]

private extension CreditJSON {
    static func decodeCreditObject(_ data: Data) throws(APICreditReadFailure) -> Self {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? Self else { throw .decodingFailed }
        return object
    }

    func creditObjects(_ key: String) -> [Self] {
        (self[key] as? [Any] ?? []).compactMap { $0 as? Self }
    }

    static func decimal(_ value: Any) -> Decimal? {
        let string: String
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            string = number.stringValue
        } else if let raw = value as? String {
            string = raw
        } else {
            return nil
        }
        guard string.utf8.count <= 48,
              string.range(of: #"\A-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?\z"#, options: .regularExpression) != nil,
              let decimal = Decimal(string: string, locale: Locale(identifier: "en_US_POSIX")),
              !decimal.isNaN else { return nil }
        return decimal
    }

    func nonNull(_ key: String) -> Any? {
        guard let value = self[key], !(value is NSNull) else { return nil }
        return value
    }

    func amount(_ key: String) -> Decimal? {
        self[key].flatMap(Self.decimal)
    }

    func creditDate(_ key: String) -> Date? {
        if let timestamp = amount(key), timestamp > 0, timestamp < 253_402_300_800 {
            return Date(timeIntervalSince1970: NSDecimalNumber(decimal: timestamp).doubleValue)
        }
        guard let string = self[key] as? String else { return nil }
        return try? Date(string, strategy: .iso8601)
    }

    var grantKind: APICreditGrant.Kind {
        (self["kind"] as? String).flatMap(APICreditGrant.Kind.init(rawValue:)) ?? .other
    }

    /// TypeSafe documents no list of reasons, so this reads the words in
    /// whatever spelling arrives ("signupBonus", "sign-up bonus"). A reason
    /// with none of them stays `.other`.
    var typeSafeGrantKind: APICreditGrant.Kind {
        if grantKind != .other { return grantKind }
        let words = Set((self["reason"] as? String ?? "")
            .replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression)
            .lowercased()
            .split { !$0.isLetter }
            .map(String.init))
        func has(_ candidates: String...) -> Bool { !words.isDisjoint(with: candidates) }
        if has("purchase", "purchased", "topup", "payment", "paid") || words.isSuperset(of: ["top", "up"]) { return .purchased }
        if has("subscription", "plan") { return .subscriptionGrant }
        if has("monthly") { return .monthly }
        if has("promotional", "promotion", "promo", "bonus", "signup", "welcome", "free", "trial", "gift", "coupon", "referral",
               "starter", "onboarding", "initial")
            || words.isSuperset(of: ["sign", "up"]) { return .promotional }
        return .other
    }

    func grant(
        namespace: String, fallbackID: String, kind: APICreditGrant.Kind, remaining: Decimal,
        limit: Decimal?, expiresAt: Date?, observedAt: Date, issuedAt: Date? = nil, startsAt: Date? = nil
    ) -> APICreditGrant {
        let state: APICreditGrant.State
        if let expiresAt, expiresAt <= observedAt { state = .expired }
        else if remaining <= 0 { state = .usedUp }
        else if let startsAt, startsAt > observedAt { state = .pending }
        else { state = .available }
        let suppliedID = (self["id"] as? String).flatMap { $0.isEmpty ? nil : "id:" + $0 }
        // Some ledgers omit an ID but give both ends of the grant. A
        // timestamp pair scoped to this wallet survives array reordering.
        let datedID = if let issued = issuedAt ?? startsAt, let expiresAt {
            "dated:\(kind.rawValue):\(issued.timeIntervalSince1970):\(expiresAt.timeIntervalSince1970)"
        } else { nil as String? }
        let stableID = suppliedID ?? datedID
        return APICreditGrant(
            namespace: namespace, providerID: stableID ?? "row:" + fallbackID,
            kind: kind, state: state, hasStableID: stableID != nil, remaining: remaining, limit: limit,
            issuedAt: issuedAt, startsAt: startsAt, expiresAt: expiresAt
        )
    }
}
