import Foundation
import SQLite3
import SweetCookieKit
import XCTest
@testable import VibeBarCore

final class BrowserCookieImportStatusTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let secretPath = "/Users/example/Library/Cookies/Cookies.binarycookies"

    private func classify(
        _ error: Error, _ browser: Browser, _ access: BrowserDataAccessProbe.Status = .readable
    ) -> BrowserCookieImportFailure {
        .classify(error, browser: browser, access: access)
    }

    func testLibraryErrorsMapToCategories() {
        XCTAssertEqual(classify(BrowserCookieError.accessDenied(browser: .chrome, details: ""), .chrome), .keychainDenied(.chrome))
        XCTAssertEqual(classify(BrowserCookieError.accessDenied(browser: .safari, details: ""), .safari), .storeUnreadable(.safari))
        XCTAssertEqual(classify(BrowserCookieError.loadFailed(browser: .chrome, details: ""), .chrome, .denied), .storeUnreadable(.chrome))
        XCTAssertEqual(classify(BrowserCookieError.loadFailed(browser: .chrome, details: ""), .chrome), .dataUnusable(.chrome))
        XCTAssertEqual(classify(BrowserCookieError.notFound(browser: .firefox, details: ""), .firefox, .missing), .storeMissing(.firefox))
        XCTAssertEqual(classify(BrowserCookieError.notFound(browser: .firefox, details: ""), .firefox, .denied), .storeUnreadable(.firefox))
    }

    func testEveryFailureHasAMessageAndNamesItsBrowser() {
        for failure in [
            .keychainDenied(.chrome), .storeUnreadable(.chrome), .dataUnusable(.chrome), .storeMissing(.chrome)
        ] as [BrowserCookieImportFailure] {
            XCTAssertTrue(failure.message.hasPrefix(Browser.chrome.displayName), failure.message)
        }
        let messages = ([
            .keychainDenied(.chrome), .storeUnreadable(.chrome), .dataUnusable(.chrome), .storeMissing(.chrome),
            .noSession, .noBrowser, .saveFailed
        ] as [BrowserCookieImportFailure]).map(\.message)
        XCTAssertEqual(Set(messages).count, messages.count, "Two reasons must not read the same.")
    }

    func testTheMostUsefulReasonLeads() {
        let report = BrowserCookieImportReport(access: { _ in .denied })
        report.recordError(BrowserCookieError.accessDenied(browser: .safari, details: secretPath), browser: .safari)
        report.record(.noSession)
        XCTAssertEqual(report.failures.first, .noSession, "Signed out of Chrome is not a Safari problem.")
        report.recordError(BrowserCookieError.accessDenied(browser: .chrome, details: ""), browser: .chrome)
        XCTAssertEqual(report.failures, [.keychainDenied(.chrome), .noSession, .storeUnreadable(.safari)])

        let status = BrowserCookieImportStatus.failure(site: "claude.ai", report: report)
        XCTAssertEqual(status.tone, .attention)
        XCTAssertEqual(status.message, BrowserCookieImportFailure.keychainDenied(.chrome).message)
        XCTAssertTrue(status.help.contains(BrowserCookieImportFailure.noSession.message))
        XCTAssertFalse(status.help.contains("example"))
        XCTAssertFalse(status.help.contains("/Users"))
    }

    func testAnImportWithNothingToReadSaysSo() {
        XCTAssertEqual(BrowserCookieImportReport(access: { _ in .missing }).failures, [.noBrowser])
    }

    func testSuccessNamesTheSiteAndHidesPersonalText() {
        let status = BrowserCookieImportStatus.imported(site: "claude.ai", sourceLabel: "Google Chrome (person@example.com)")
        XCTAssertEqual(status.tone, .success)
        XCTAssertTrue(status.message.hasPrefix("claude.ai · Google Chrome"))
        XCTAssertFalse(status.message.contains("person@"))

        let unverified = BrowserCookieImportStatus.importedUnverified(
            site: "gemini.google.com", sourceLabel: "Safari",
            reason: "Rejected synthetic-token-0123456789abcdef at \(secretPath)"
        )
        XCTAssertEqual(unverified.tone, .attention)
        XCTAssertFalse(unverified.message.contains("0123456789abcdef"))
        XCTAssertFalse(unverified.message.contains("/Users/example"))
    }

    func testABrowserHiddenByMacOSIsReportedWithoutAnError() {
        let report = BrowserCookieImportReport(access: { _ in .denied })
        // Installed, but its profile directory cannot be listed.
        let detection = BrowserDetection(
            homeDirectory: "/synthetic",
            fileExists: { $0.hasSuffix(".app") },
            directoryContents: { _ in nil }
        )
        report.recordHidden(in: [.chrome], detection: detection)
        XCTAssertEqual(report.failures, [.storeUnreadable(.chrome)])
    }

    func testUndecryptableCookiesAreToldApartFromASignedOutBrowser() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("Synthetic Cookies")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
        CREATE TABLE cookies (host_key TEXT, value TEXT, encrypted_value BLOB, expires_utc INTEGER);
        INSERT INTO cookies VALUES ('.claude.ai', '', x'763130AA', 0);
        INSERT INTO cookies VALUES ('.grok.com', '', x'763130AA', 1);
        INSERT INTO cookies VALUES ('.chatgpt.com', 'plain', x'', 0);
        """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        func encrypted(_ domain: String) -> Bool {
            BrowserCookieImportReport.hasEncryptedCookies(at: url, domains: [domain], now: now)
        }
        XCTAssertTrue(encrypted("claude.ai"))
        XCTAssertFalse(encrypted("grok.com"), "Expired cookies are no session.")
        XCTAssertFalse(encrypted("chatgpt.com"))
        XCTAssertFalse(encrypted("gemini.google.com"))
    }

    func testAMiscImportReportsAnUnreadableBrowser() {
        func outcome(_ failure: BrowserCookieImportFailure?) -> MiscCookieResolver.BatchImportOutcome.Result {
            MiscCookieResolver.AttemptedImport(session: nil, blockedByCooldown: [], failure: failure).emptyOutcome
        }
        XCTAssertEqual(outcome(.storeUnreadable(.safari)), .browserUnreadable(.storeUnreadable(.safari)))
        XCTAssertEqual(outcome(.dataUnusable(.chrome)), .browserUnreadable(.dataUnusable(.chrome)))
        XCTAssertEqual(outcome(.noSession), .noSessionFound)
        XCTAssertEqual(outcome(nil), .noSessionFound)
    }
}
