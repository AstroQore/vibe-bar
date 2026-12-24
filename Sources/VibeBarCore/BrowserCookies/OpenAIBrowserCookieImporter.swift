import Foundation
import SweetCookieKit

public enum OpenAIBrowserCookieImporter {
    public struct Result: Sendable {
        public let header: String
        public let sourceLabel: String
        public let cookieCount: Int
    }

    public static let cookieDomains = ["chatgpt.com", "chat.openai.com", "openai.com"]
    static let loginCookies = BrowserLoginCookies(
        names: ["__Secure-next-auth.session-token"],
        // A long token is split into numbered cookies.
        prefixes: ["__Secure-next-auth.session-token."]
    )

    public static func importAndStoreFromBrowsers(
        allowKeychainPrompt: Bool = false,
        importOrder: BrowserCookieImportOrder = BrowserCookieImportPreference.order,
        detection: BrowserDetection = BrowserDetection(),
        client: BrowserCookieClient = BrowserCookieClient(),
        logger: ((String) -> Void)? = nil,
        report: BrowserCookieImportReport? = nil
    ) throws -> Result? {
        guard let result = importFromBrowsers(
            allowKeychainPrompt: allowKeychainPrompt,
            importOrder: importOrder,
            detection: detection,
            client: client,
            logger: logger,
            report: report
        ) else {
            return nil
        }
        try OpenAIWebCookieStore.writeCookieHeader(result.header, source: .browser)
        return result
    }

    public static func importFromBrowsers(
        allowKeychainPrompt: Bool = false,
        importOrder: BrowserCookieImportOrder = BrowserCookieImportPreference.order,
        detection: BrowserDetection = BrowserDetection(),
        client: BrowserCookieClient = BrowserCookieClient(),
        logger: ((String) -> Void)? = nil,
        report: BrowserCookieImportReport? = nil
    ) -> Result? {
        let candidates = importOrder.cookieImportCandidates(
            using: detection,
            allowKeychainPrompt: allowKeychainPrompt
        )
        report?.recordHidden(in: importOrder, detection: detection)
        guard !candidates.isEmpty else { return nil }

        let query = BrowserCookieQuery(domains: cookieDomains)

        for browser in candidates {
            let stores: [BrowserCookieStoreRecords]
            do {
                stores = try client.vibeBarRecords(
                    matching: query,
                    in: browser,
                    allowKeychainPrompt: allowKeychainPrompt,
                    logger: logger
                )
            } catch {
                BrowserCookieAccessGate.recordIfNeeded(error)
                report?.recordError(error, browser: browser)
                logger?("\(browser.displayName) OpenAI cookie import failed: \(SafeLog.sanitize(error.localizedDescription))")
                continue
            }

            // Any useful cookie makes a header here, so a login cookie that
            // could not be decrypted would otherwise pass for a good import.
            if let report, !stores.contains(where: { $0.records.contains { isLoginCookie($0.name) } }),
               BrowserCookieImportReport.lockedLogin(
                   in: browser, read: stores, login: loginCookies, domains: cookieDomains, client: client
               ) == .present {
                report.record(.dataUnusable(browser))
                continue
            }

            for store in stores {
                let pairs = store.records.map { record in
                    (name: record.name, value: record.value)
                }
                guard let header = OpenAIWebCookieStore.cookieHeader(from: pairs) else { continue }
                let label = "\(browser.displayName) (\(store.store.profile.name))"
                return Result(header: header, sourceLabel: label, cookieCount: store.records.count)
            }
            report?.recordNoSession(
                in: browser,
                read: stores,
                login: loginCookies,
                domains: cookieDomains,
                client: client
            )
        }

        return nil
    }

    private static func isLoginCookie(_ name: String) -> Bool {
        loginCookies.names.contains(name) || loginCookies.prefixes.contains { name.hasPrefix($0) }
    }
}
