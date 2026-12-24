import Foundation
import SweetCookieKit

/// One explicitly allowed cookie, scoped to a console host. The imported
/// value lives only for the request and never enters the credential vault.
struct ConsoleCreditBrowserSession: Sendable {
    let host: String
    let name: String
    let requestPath: String

    static let anthropic = Self(host: "platform.claude.com", name: "sessionKey", requestPath: "/api/organizations")
    static let typeSafe = Self(host: "console.typesafe.ai", name: "session", requestPath: "/api/billing/overview")

    func resolve(allowKeychainPrompt: Bool) -> String? {
        let order = BrowserCookieImportPreference.order
        let browsers = order.cookieImportCandidates(
            using: BrowserDetection(), allowKeychainPrompt: allowKeychainPrompt
        )
        let client = BrowserCookieClient()
        let query = BrowserCookieQuery(domains: [host], domainMatch: .exact)
        for browser in browsers {
            guard !Task.isCancelled else { return nil }
            guard let stores = try? client.vibeBarRecords(
                matching: query, in: browser, allowKeychainPrompt: allowKeychainPrompt
            ) else { continue }
            for store in stores {
                if let header = header(from: store.records, now: query.referenceDate) {
                    return header
                }
            }
        }
        return nil
    }

    func header(from records: [BrowserCookieRecord], now: Date) -> String? {
        let candidates = records.filter { record in
            record.domain.lowercased() == host && record.name == name
                && (record.expires.map { $0 > now } ?? true)
                && record.path.hasPrefix("/")
                && (requestPath == record.path
                    || requestPath.hasPrefix(record.path.hasSuffix("/") ? record.path : record.path + "/"))
                && Self.isCookieValue(record.value)
        }
        guard let record = candidates.max(by: { $0.path.count < $1.path.count }) else { return nil }
        return "\(name)=\(record.value)"
    }

    private static func isCookieValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (0x21...0x7e).contains($0) && $0 != 0x22 && $0 != 0x2c && $0 != 0x3b && $0 != 0x5c
        }
    }
}
