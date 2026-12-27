import CryptoKit
import Foundation

/// Reads the promotional credits of a Google account's Cloud billing accounts
/// from the service behind `aistudio.google.com/billing`.
///
/// The service is internal to AI Studio and undocumented, so its answers are
/// read by position and anything unexpected is an error, never a zero. Each
/// call needs the account's cookies, a signature made from them, and the API
/// key AI Studio hands to every visitor. All three stay in memory.
public struct GoogleCloudCreditReader: APICreditReader {
    typealias Candidates = @Sendable (ConsoleBrowserCreditAccess) -> [ConsoleCreditBrowserSession.CandidateBatch]

    /// Where the person signs in.
    public static let site = "aistudio.google.com"
    private static let origin = "https://aistudio.google.com"
    /// The one page of the site that needs no sign-in. It carries the same
    /// configuration as the signed-in ones, so it is asked without cookies.
    static let configurationURL = URL(string: "https://aistudio.google.com/welcome")!
    static let serviceURL = URL(string: "https://alkalimakersuite-pa.clients6.google.com/$rpc/"
        + "google.internal.alkali.applications.makersuite.v1.MakerSuiteService")!

    private let http: ConsoleCreditHTTP
    private let candidates: Candidates
    private let now: @Sendable () -> Date

    public init() { self.init(http: ConsoleCreditHTTP(), candidates: Self.sessions) }

    init(http: ConsoleCreditHTTP, candidates: @escaping Candidates, now: @escaping @Sendable () -> Date = { Date() }) {
        self.http = http
        self.candidates = candidates
        self.now = now
    }

    public func readCredits(using credential: ConsoleBrowserCreditAccess) async -> Result<APICredits, APICreditReadFailure> {
        await readObservation(using: credential).result
    }

    package func readObservation(using credential: ConsoleBrowserCreditAccess) async -> ConsoleCreditObservation {
        // Asked for once, and only when there is a session to use it with.
        var keys: [String] = []
        return await readBrowserCredits(
            candidates: candidates(credential), identity: Self.identity
        ) { (cookie: String) async throws(APICreditReadFailure) -> APICredits in
            if keys.isEmpty { keys = try await readAPIKeys() }
            return try await readCredits(cookie: cookie, keys: keys)
        }
    }

    // MARK: - Session

    /// The session Gemini Web imported, then the browsers' own. An import
    /// starts with the browsers. Nothing read here is written back.
    private static func sessions(_ access: ConsoleBrowserCreditAccess) -> [ConsoleCreditBrowserSession.CandidateBatch] {
        let stored: ConsoleCreditBrowserSession.CandidateBatch = {
            GeminiWebCookieStore.candidateCookieHeaders().compactMap(accountCookies)
        }
        let browsers: [ConsoleCreditBrowserSession.CandidateBatch] = ConsoleCreditBrowserSession.googleCloud
            .candidates(allowKeychainPrompt: access.allowKeychainPrompt)
            .map { load in { try load().compactMap(accountCookies) } }
        return access.allowKeychainPrompt ? browsers + [stored] : [stored] + browsers
    }

    /// Cookies Google scopes to one host. The stored header has Gemini's.
    private static let hostCookieNames: Set<String> = ["OSID", "__Secure-OSID", "COMPASS"]

    /// The account-wide part of a cookie header, or nil when it cannot sign a
    /// request.
    static func accountCookies(_ header: String) -> String? {
        let pairs = CookieHeaderNormalizer.pairs(from: header).filter { !hostCookieNames.contains($0.name) }
        let kept = pairs.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        return authorization(cookies: kept, at: .distantPast) == nil ? nil : kept
    }

    private static func signingSecret(_ cookies: String) -> String? {
        let pairs = CookieHeaderNormalizer.pairs(from: cookies)
        return ["SAPISID", "__Secure-3PAPISID"].lazy.compactMap { name in
            pairs.first { $0.name == name && !$0.value.isEmpty }?.value
        }.first
    }

    /// Google renews some of these cookies between reads. The signing secret
    /// lasts as long as the sign-in, so it is what names the session.
    static func identity(_ cookies: String) -> Int { (signingSecret(cookies) ?? cookies).hashValue }

    /// Google's own first-party scheme: one hash per signing cookie, each of
    /// `<seconds> <secret> <origin>`.
    static func authorization(cookies: String, at date: Date) -> String? {
        guard let secret = signingSecret(cookies) else { return nil }
        let pairs = CookieHeaderNormalizer.pairs(from: cookies)
        let seconds = Int64(date.timeIntervalSince1970)
        func signed(_ scheme: String, _ secret: String) -> String {
            let hash = Insecure.SHA1.hash(data: Data("\(seconds) \(secret) \(origin)".utf8))
                .map { String(format: "%02x", $0) }.joined()
            return "\(scheme) \(seconds)_\(hash)"
        }
        var parts = [signed("SAPISIDHASH", secret)]
        for (scheme, name) in [("SAPISID1PHASH", "__Secure-1PAPISID"), ("SAPISID3PHASH", "__Secure-3PAPISID")] {
            if let value = pairs.first(where: { $0.name == name && !$0.value.isEmpty })?.value {
                parts.append(signed(scheme, value))
            }
        }
        return parts.joined(separator: " ")
    }

    // MARK: - API key

    private func readAPIKeys() async throws(APICreditReadFailure) -> [String] {
        do throws(APICreditReadFailure) {
            return try await http.get(
                Self.configurationURL, provider: .googleCloud,
                headers: ["Accept": "text/html", "User-Agent": BrowserRequestHeaders.chromeUserAgent],
                expectsHTML: true, parse: Self.parseAPIKeys
            )
        } catch .sessionExpired {
            // No session was sent, so a sign-in page here says nothing about one.
            throw .decodingFailed
        }
    }

    /// The keys in the page's configuration, the one its service calls use
    /// first. That field's name is generated and may change, so the page's
    /// other keys follow it.
    static func parseAPIKeys(_ data: Data) throws(APICreditReadFailure) -> [String] {
        let page = String(decoding: data, as: UTF8.self)
        let named = page.matches(of: #/"WIu0Nc":"(AIza[0-9A-Za-z_-]{35})"/#).map { String($0.1) }
        let quoted = page.matches(of: #/"(AIza[0-9A-Za-z_-]{35})"/#).map { String($0.1) }
        var seen: Set<String> = []
        let keys = (named + quoted).filter { seen.insert($0).inserted }.prefix(3)
        guard !keys.isEmpty else { throw .decodingFailed }
        return Array(keys)
    }

    // MARK: - Service

    private func readCredits(cookie: String, keys: [String]) async throws(APICreditReadFailure) -> APICredits {
        let (accounts, key) = try await readAccounts(cookie: cookie, keys: keys)
        var wallets: [APICreditWallet] = []
        var walletNumbers: [Int] = []
        var denied = 0
        var failures: [APICreditReadFailure] = []
        let observedAt = now()
        for (index, account) in accounts.enumerated() {
            if Task.isCancelled { throw .temporarilyUnavailable }
            do {
                let found = try await call("BatchGetCredits", [[account.resource]], cookie: cookie, key: key) {
                    data throws(APICreditReadFailure) in try Self.parseCredits(data, account: account, observedAt: observedAt)
                }
                wallets += found
                walletNumbers += found.map { _ in index + 1 }
            } catch .sessionExpired {
                throw .sessionExpired
            } catch .denied {
                denied += 1
            } catch {
                failures.append(error)
            }
        }
        if wallets.isEmpty, !accounts.isEmpty { throw failures.first ?? .denied }
        return APICredits(
            wallets: wallets, source: .consoleSession,
            organizations: .init(total: accounts.count, walletNumbers: walletNumbers, denied: denied, failed: failures.count)
        )
    }

    /// Also settles which key the service takes. A key it refuses answers
    /// 400 or 403, which is what an account without access answers too.
    private func readAccounts(
        cookie: String, keys: [String]
    ) async throws(APICreditReadFailure) -> (accounts: [BillingAccount], key: String) {
        var refusal: APICreditReadFailure?
        for key in keys {
            do throws(APICreditReadFailure) {
                return (try await call("ListBillingAccounts", [], cookie: cookie, key: key, parse: Self.parseAccounts), key)
            } catch {
                guard error == .denied || error == .httpStatus(400) else { throw error }
                refusal = refusal ?? error
            }
        }
        throw refusal ?? .decodingFailed
    }

    private func call<Value>(
        _ method: String, _ body: [[String]], cookie: String, key: String,
        parse: (Data) throws(APICreditReadFailure) -> Value
    ) async throws(APICreditReadFailure) -> Value {
        guard let authorization = Self.authorization(cookies: cookie, at: now()),
              let body = try? JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes) else {
            throw .noCredential
        }
        return try await http.post(
            Self.serviceURL.appending(path: method), json: body, provider: .googleCloud,
            headers: [
                "Content-Type": "application/json+protobuf",
                "Accept": "*/*",
                "Cookie": cookie,
                "Authorization": authorization,
                "X-Goog-Api-Key": key,
                // The first account of the session, the one Gemini Web reads.
                "X-Goog-AuthUser": "0",
                "X-User-Agent": "grpc-web-javascript/0.1",
                // The signature is bound to the origin, the key to the referrer.
                "Origin": Self.origin,
                "Referer": Self.origin + "/",
                "User-Agent": BrowserRequestHeaders.chromeUserAgent,
            ],
            parse: parse
        )
    }

    // MARK: - Answers

    struct BillingAccount: Equatable {
        /// `billingAccounts/<id>`, used for the next request only.
        let resource: String
        let currency: String?
    }

    static func parseAccounts(_ data: Data) throws(APICreditReadFailure) -> [BillingAccount] {
        var seen: Set<String> = []
        var accounts: [BillingAccount] = []
        for row in try rows(data) {
            guard let resource = row.first as? String,
                  resource.wholeMatch(of: #/billingAccounts/[0-9A-Za-z-]+/#) != nil else { throw .decodingFailed }
            if seen.insert(resource).inserted {
                accounts.append(BillingAccount(resource: resource, currency: currency(value(row, 2))))
            }
        }
        return accounts
    }

    /// One wallet per currency, or an empty one for an account without credits.
    /// One credit that cannot be read fails the account: leaving it out would
    /// replace a whole reading with a part of it.
    static func parseCredits(
        _ data: Data, account: BillingAccount, observedAt: Date
    ) throws(APICreditReadFailure) -> [APICreditWallet] {
        let rows = try rows(data)
        var units: [String] = []
        var grants: [String: [APICreditGrant]] = [:]
        for (index, row) in rows.enumerated() {
            let (unit, grant) = try grant(row, index: index, account: account, observedAt: observedAt)
            if grants[unit] == nil { units.append(unit) }
            grants[unit, default: []].append(grant)
        }
        if units.isEmpty { units = [account.currency ?? APICreditWallet.creditsUnit] }
        return units.map { APICreditWallet(unit: $0, observedAt: observedAt, grants: grants[$0] ?? []) }
    }

    private static func grant(
        _ row: [Any], index: Int, account: BillingAccount, observedAt: Date
    ) throws(APICreditReadFailure) -> (unit: String, grant: APICreditGrant) {
        // One account was asked for, so a credit of another means the answer is
        // not what this reads.
        if let owner = value(row, 1) as? String, owner != account.resource { throw .decodingFailed }
        let limit = try money(value(row, 2))
        let used = try money(value(row, 3))
        let left = try money(value(row, 4))
        guard let unit = (left ?? limit)?.currency else { throw .decodingFailed }
        // Every amount below is in `unit`, or is not used.
        let total = limit?.currency == unit ? limit?.amount : nil
        guard let remaining = left?.amount ?? total.flatMap({ total in
            used?.currency == unit ? used.map { max(0, total - $0.amount) } : nil
        }) else { throw .decodingFailed }
        let startsAt = date(value(row, 7))
        let expiresAt = date(value(row, 8))
        let state: APICreditGrant.State
        if let expiresAt, expiresAt <= observedAt { state = .expired }
        else if remaining <= 0 { state = .usedUp }
        else if let startsAt, startsAt > observedAt { state = .pending }
        else { state = .available }
        // Several credits of one account can share a name, never an id.
        let id = (value(row, 5) as? String).flatMap { $0.isEmpty ? nil : $0 }
        return (unit, APICreditGrant(
            namespace: "google-cloud:" + account.resource, providerID: id.map { "id:" + $0 } ?? "row:\(index)",
            kind: .promotional, state: state, hasStableID: id != nil, name: value(row, 0) as? String,
            remaining: remaining, limit: total, startsAt: startsAt, expiresAt: expiresAt
        ))
    }

    /// The first field of the answer, which is always the list. An empty
    /// message drops it.
    private static func rows(_ data: Data) throws(APICreditReadFailure) -> [[Any]] {
        var text = String(decoding: data, as: UTF8.self)
        if text.hasPrefix(")]}'") { text.removeFirst(4) }
        guard let root = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any] else { throw .decodingFailed }
        guard let list = value(root, 0) else { return [] }
        guard let rows = list as? [[Any]] else { throw .decodingFailed }
        return rows
    }

    private static func value(_ row: [Any], _ index: Int) -> Any? {
        guard row.indices.contains(index), !(row[index] is NSNull) else { return nil }
        return row[index]
    }

    /// `[currency, "units", nanos]`. A field that is zero is left out, so a
    /// currency alone is a balance of nothing. Nil only when the amount itself
    /// was left out; one that cannot be read is a failure.
    private static func money(_ field: Any?) throws(APICreditReadFailure) -> (currency: String, amount: Decimal)? {
        guard let field else { return nil }
        guard let parts = field as? [Any], let currency = currency(value(parts, 0)) else { throw .decodingFailed }
        let units = value(parts, 1), nanos = value(parts, 2)
        guard let whole = units == nil ? 0 : integer(units),
              let fraction = nanos == nil ? 0 : integer(nanos),
              (-999_999_999...999_999_999).contains(fraction) else { throw .decodingFailed }
        return (currency, Decimal(whole) + Decimal(fraction) / 1_000_000_000)
    }

    private static func currency(_ field: Any?) -> String? {
        guard let code = field as? String, code.wholeMatch(of: #/[A-Z]{3}/#) != nil else { return nil }
        return code
    }

    private static func date(_ field: Any?) -> Date? {
        guard let parts = field as? [Any], let seconds = integer(value(parts, 0)),
              (1..<253_402_300_800).contains(seconds) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    /// 64-bit integers arrive as strings, smaller ones as numbers.
    private static func integer(_ field: Any?) -> Int64? {
        if let text = field as? String { return Int64(text) }
        return (field as? NSNumber).flatMap { Int64($0.stringValue) }
    }
}
