import Foundation
import SweetCookieKit

/// The explicitly allowed cookies of one console host. The imported values
/// live only for the request and never enter the credential vault.
struct ConsoleCreditBrowserSession: Sendable {
    let host: String
    let parentDomain: String
    let cookies: Cookies
    let requestPath: String

    enum Cookies: Sendable {
        /// One cookie; each match is a session to try.
        case named(String)
        /// The Google account cookies `GeminiWebCookieStore` keeps.
        case googleAccount
    }

    static let anthropic = Self(
        host: "platform.claude.com", parentDomain: "claude.com", cookies: .named("sessionKey"), requestPath: "/api/organizations"
    )
    static let googleCloud = Self(
        host: "alkalimakersuite-pa.clients6.google.com", parentDomain: "google.com", cookies: .googleAccount, requestPath: "/$rpc/"
    )

    /// Load one browser at a time so a valid session avoids later imports.
    typealias CandidateBatch = @Sendable () throws -> [String]

    func candidates(allowKeychainPrompt: Bool) -> [CandidateBatch] {
        let detection = BrowserDetection()
        let preferred = BrowserCookieImportPreference.order
        let warm = MiscCookieResolver.warmKeychainBrowserIDs
        let order = allowKeychainPrompt
            ? MiscCookieResolver.cooldownPartition(preferred, detection: detection).eligible
            : preferred
        let interactive = allowKeychainPrompt
            ? order.cookieImportCandidates(using: detection, allowKeychainPrompt: true)
            : []
        let silent = order.cookieImportCandidates(
            using: detection, allowKeychainPrompt: false, warmKeychainBrowsers: warm,
            recordInteractionCooldown: false
        )
        let browsers = interactive + silent.filter { !interactive.contains($0) }
        var batches: [CandidateBatch] = browsers.map { browser in
            let mayPrompt = interactive.contains(browser)
            return {
                try loadHeaders(in: browser, mayPrompt: mayPrompt) { query in
                    try BrowserCookieClient().records(matching: query, in: browser, logger: nil)
                }
            }
        }
        // A source that can only be accessed interactively or is in a
        // cooldown has not been checked for a session on this refresh.
        if preferred.contains(where: { !browsers.contains($0) && detection.isCookieSourceAvailable($0) }) {
            batches.append { throw APICreditReadFailure.browserUnavailable }
        }
        return batches
    }

    func loadHeaders(
        in browser: Browser,
        mayPrompt: Bool,
        readRecords: (BrowserCookieQuery) throws -> [BrowserCookieStoreRecords]
    ) throws -> [String] {
        let query = BrowserCookieQuery(domains: [host, parentDomain], domainMatch: .exact)
        let stores: [BrowserCookieStoreRecords]
        do {
            // Candidate selection already checked access without installing
            // a shared cooldown during silent preflight.
            stores = try readRecords(query)
        } catch BrowserCookieError.notFound {
            return []
        } catch {
            if mayPrompt { BrowserCookieAccessGate.recordIfNeeded(error) }
            MiscCookieResolver.clearKeychainWarmth(browser)
            throw error
        }
        let matchingHeaders = stores.flatMap { headers(from: $0.records, now: query.referenceDate) }
        if !matchingHeaders.isEmpty { MiscCookieResolver.markKeychainWarm(browser) }
        return matchingHeaders
    }

    func headers(from records: [BrowserCookieRecord], now: Date) -> [String] {
        let usable = records.filter { record in
            let domain = String(record.domain.drop(while: { $0 == "." })).lowercased()
            let matchesHost = domain == host
                || (record.scope == .domain && domain == parentDomain && host.hasSuffix("." + domain))
            return matchesHost
                && (record.expires.map { $0 > now } ?? true)
                && record.path.hasPrefix("/")
                && (requestPath == record.path
                    || requestPath.hasPrefix(record.path.hasSuffix("/") ? record.path : record.path + "/"))
                && Self.isCookieValue(record.value)
        }
        switch cookies {
        case let .named(name):
            return usable.filter { $0.name == name }
                .sorted { $0.path.count > $1.path.count }
                .map { "\(name)=\($0.value)" }
        case .googleAccount:
            return GeminiBrowserCookieImporter.sessionHeader(from: usable, host: host, path: requestPath).map { [$0] } ?? []
        }
    }

    private static func isCookieValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (0x21...0x7e).contains($0) && $0 != 0x22 && $0 != 0x2c && $0 != 0x3b && $0 != 0x5c
        }
    }
}
