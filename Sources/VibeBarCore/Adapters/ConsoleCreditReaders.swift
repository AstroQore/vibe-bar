import CoreFoundation
import Foundation

/// The browser access level belongs to the initiating user action.
public struct ConsoleBrowserCreditAccess: Sendable {
    let allowKeychainPrompt: Bool

    public init(allowKeychainPrompt: Bool = false) {
        self.allowKeychainPrompt = allowKeychainPrompt
    }
}

/// `identity` tells one sign-in from another. A provider that rotates cookies
/// within a session names the part that stays.
func readBrowserCredits(
    candidates: [ConsoleCreditBrowserSession.CandidateBatch],
    identity: (String) -> Int = { $0.hashValue },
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
                return ConsoleCreditObservation(result: .success(credits), session: .identified(identity(header)))
            } catch .sessionExpired {
                continue
            } catch {
                return ConsoleCreditObservation(result: .failure(error), session: .identified(identity(header)))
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

/// Reads the OpenAI Platform balance with a `sess-` session bearer, which is
/// either pasted or obtained from a browser signed in to platform.openai.com.
public struct OpenAIConsoleCreditReader: APICreditReader {
    typealias BrowserLogins = @Sendable (_ interactive: Bool) -> [OpenAIPlatformBrowserLogin.Batch]

    private static let billingURL = URL(string: "https://api.openai.com/v1/dashboard/billing")!
    private static let loginURL = URL(string: "https://api.openai.com/dashboard/onboarding/login")!
    private let http: ConsoleCreditHTTP
    private let store: OpenAIConsoleSessionStore
    private let browserLogins: BrowserLogins
    private let renewals: OpenAIConsoleRenewalLimit

    public init() { self.init(http: ConsoleCreditHTTP()) }

    init(
        http: ConsoleCreditHTTP,
        store: OpenAIConsoleSessionStore = .vault,
        browserLogins: @escaping BrowserLogins = { OpenAIPlatformBrowserLogin.batches(interactive: $0) },
        renewals: OpenAIConsoleRenewalLimit = .shared
    ) {
        self.http = http
        self.store = store
        self.browserLogins = browserLogins
        self.renewals = renewals
    }

    public func readCredits(using credential: String) async -> Result<APICredits, APICreditReadFailure> {
        do throws(APICreditReadFailure) {
            return .success(try await readCredits(using: OpenAIConsoleSession(token: credential)))
        } catch {
            return .failure(error)
        }
    }

    /// The person pressed Import: trade the browser's login for a session,
    /// keep that session, and read with it. A failure leaves the stored
    /// session as it was.
    package func importObservation() async -> ConsoleCreditObservation {
        let session: OpenAIConsoleSession
        let revision = store.revision()
        do throws(APICreditReadFailure) {
            session = try await exchangeBrowserLogin(interactive: true, keeping: nil)
            try save(session, ifRevision: revision)
        } catch {
            return ConsoleCreditObservation(result: .failure(error), session: .unknown)
        }
        await renewals.recordImport()
        return await observe(session)
    }

    package func readStoredObservation() async -> ConsoleCreditObservation {
        let session: OpenAIConsoleSession
        let revision = store.revision()
        do {
            session = try store.read()
        } catch KeychainStore.KeychainError.itemNotFound {
            return ConsoleCreditObservation(result: .failure(.noCredential), session: .removed)
        } catch {
            return ConsoleCreditObservation(result: .failure(.vaultUnavailable), session: .unknown)
        }
        let observation = await observe(session)
        switch observation.result {
        case .success:
            await renewals.recordHealthyRead()
            return observation
        case .failure(.browserSignInNeeded):
            // Each exchange may open another session at OpenAI, so an expired
            // one is replaced once, and not again until the limit allows it.
            // Without an organization nothing ties the browser's current login
            // to this session, so only the person can import again.
            guard let organization = session.organization, await renewals.claim() else { return observation }
            do throws(APICreditReadFailure) {
                let renewed = try await exchangeBrowserLogin(interactive: false, keeping: organization)
                try save(renewed, ifRevision: revision)
                return await observe(renewed)
            } catch .noCredential, .browserUnavailable {
                return observation
            } catch {
                return ConsoleCreditObservation(result: .failure(error), session: .identified(session.identity))
            }
        case .failure:
            return observation
        }
    }

    private func observe(_ session: OpenAIConsoleSession) async -> ConsoleCreditObservation {
        do throws(APICreditReadFailure) {
            let credits = try await readCredits(using: session)
            return ConsoleCreditObservation(result: .success(credits), session: .identified(session.identity))
        } catch {
            let failure = error == .sessionExpired && session.isImported ? .browserSignInNeeded : error
            return ConsoleCreditObservation(result: .failure(failure), session: .identified(session.identity))
        }
    }

    private func save(_ session: OpenAIConsoleSession, ifRevision revision: UInt64) throws(APICreditReadFailure) {
        guard !Task.isCancelled else { throw .temporarilyUnavailable }
        let isSaved: Bool
        do {
            isSaved = try store.write(session, revision)
        } catch {
            throw .vaultUnavailable
        }
        // Pasted or cleared meanwhile. The settings row has already dropped
        // this read, so its result is not shown.
        guard isSaved else { throw .temporarilyUnavailable }
    }

    // MARK: - Browser login

    /// Tries one browser profile after another. The access token is used for
    /// this request only. Its refresh token is never read: spending it would
    /// sign the browser out.
    private func exchangeBrowserLogin(
        interactive: Bool, keeping organization: String?
    ) async throws(APICreditReadFailure) -> OpenAIConsoleSession {
        var attempted: Set<String> = []
        var rejection: APICreditReadFailure?
        var isUnavailable = false
        for load in browserLogins(interactive) {
            guard !Task.isCancelled else { throw .temporarilyUnavailable }
            let logins: [OpenAIPlatformBrowserLogin]
            do {
                logins = try load()
            } catch {
                isUnavailable = true
                continue
            }
            for login in logins where attempted.insert(login.accessToken).inserted {
                guard !login.isExpired(at: Date()) else {
                    rejection = .browserSignInNeeded
                    continue
                }
                do throws(APICreditReadFailure) {
                    return try await http.post(
                        Self.loginURL, json: Data("{}".utf8), provider: .openAI,
                        headers: ["Authorization": "Bearer \(login.accessToken)"]
                    ) { data throws(APICreditReadFailure) in
                        try Self.parseLogin(data, activeOrganization: login.activeOrganization, keeping: organization)
                    }
                } catch .sessionExpired, .denied {
                    rejection = .browserSignInNeeded
                }
            }
        }
        throw rejection ?? (isUnavailable ? .browserUnavailable : .noCredential)
    }

    /// `keeping` is the organization a renewed session must still reach, so a
    /// renewal cannot move the balance to another account.
    static func parseLogin(
        _ data: Data, activeOrganization: String?, keeping: String? = nil
    ) throws(APICreditReadFailure) -> OpenAIConsoleSession {
        let object = try CreditJSON.decodeCreditObject(data)
        guard let user = object["user"] as? CreditJSON,
              let token = (user["session"] as? CreditJSON)?["sensitive_id"] as? String else { throw .decodingFailed }
        let organizations = ((user["orgs"] as? CreditJSON)?.creditObjects("data") ?? []).compactMap { item in
            (item["id"] as? String).flatMap(OpenAIConsoleSession.validatedOrganization)
                .map { (id: $0, isDefault: item["is_default"] as? Bool == true) }
        }
        // A browser that changed accounts can still name the old organization.
        func isReachable(_ id: String) -> Bool {
            organizations.isEmpty ? id == activeOrganization : organizations.contains { $0.id == id }
        }
        let organization: String?
        if let keeping {
            guard isReachable(keeping) else { throw .sessionExpired }
            organization = keeping
        } else if let activeOrganization, isReachable(activeOrganization) {
            organization = activeOrganization
        } else {
            organization = (organizations.first(where: \.isDefault) ?? organizations.first)?.id
        }
        do throws(APICreditReadFailure) {
            return OpenAIConsoleSession(
                token: try OpenAIConsoleCredentialStore.validatedToken(token),
                organization: organization, isImported: true
            )
        } catch {
            throw .decodingFailed
        }
    }

    // MARK: - Billing

    private func readCredits(using session: OpenAIConsoleSession) async throws(APICreditReadFailure) -> APICredits {
        var headers = ["Authorization": "Bearer \(try OpenAIConsoleCredentialStore.validatedToken(session.token))"]
        headers["OpenAI-Organization"] = session.organization
        let grants = try await http.get(
            Self.billingURL.appending(path: "credit_grants"), provider: .openAI, headers: headers
        ) { data throws(APICreditReadFailure) in data }
        let balance: Decimal?
        do throws(APICreditReadFailure) {
            balance = try await http.get(
                Self.billingURL.appending(path: "wallet"), provider: .openAI, headers: headers, parse: Self.parseWalletBalance
            )
        } catch .denied, .decodingFailed, .httpStatus(404) {
            // No wallet for this account: the grant total stands in for it.
            balance = nil
        }
        return try Self.parse(grants, observedAt: Date(), balance: balance)
    }

    static func parseWalletBalance(_ data: Data) throws(APICreditReadFailure) -> Decimal {
        let object = try CreditJSON.decodeCreditObject(data)
        guard let balance = object.amount("balance"),
              (object.nonNull("currency") as? String)?.uppercased() == "USD" else { throw .decodingFailed }
        return balance
    }

    static func parse(
        _ data: Data, observedAt: Date, balance: Decimal? = nil
    ) throws(APICreditReadFailure) -> APICredits {
        let object = try CreditJSON.decodeCreditObject(data)
        // The wallet leaves grants out: it reads 0 while a grant still has
        // money. The larger figure is the balance the billing page shows, and
        // cannot count purchased credit twice. A wallet below zero is money owed.
        let total = if let balance, balance < 0 {
            Optional(balance)
        } else {
            [balance, object.amount("total_available")].compactMap { $0 }.max()
        }
        // Grants carry no kind. With no paid credit left, what remains was given.
        let nothingPaid = object.amount("total_paid_available") == 0
        let granted = object.amount("total_granted")
        let used = object.amount("total_used")
        let list = (object["grants"] as? CreditJSON)?.creditObjects("data") ?? object.creditObjects("grants")
        let grants = list.enumerated().compactMap { index, grant -> APICreditGrant? in
            let limit = grant.amount("grant_amount")
            let remaining = grant.amount("remaining_amount") ?? limit.flatMap { amount in
                grant.amount("used_amount").map { max(0, amount - $0) }
            }
            guard let remaining else { return nil }
            let isScheduled = grant["is_scheduled"] as? Bool == true
            var kind = grant.grantKind
            if kind == .other, nothingPaid, remaining > 0, !isScheduled { kind = .promotional }
            return grant.grant(
                namespace: "openai-console", fallbackID: String(index), kind: kind, remaining: remaining,
                limit: limit, expiresAt: grant.creditDate("expires_at"), observedAt: observedAt,
                startsAt: grant.creditDate("effective_at"), isScheduled: isScheduled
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
        limit: Decimal?, expiresAt: Date?, observedAt: Date, issuedAt: Date? = nil, startsAt: Date? = nil, isScheduled: Bool = false
    ) -> APICreditGrant {
        // A scheduled grant whose start has passed has no usable start date.
        let startsAt = isScheduled ? startsAt.flatMap { $0 > observedAt ? $0 : nil } : startsAt
        let state: APICreditGrant.State
        if let expiresAt, expiresAt <= observedAt { state = .expired }
        else if remaining <= 0 { state = .usedUp }
        else if isScheduled || startsAt.map({ $0 > observedAt }) == true { state = .pending }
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
