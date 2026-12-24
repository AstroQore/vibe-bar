import Foundation
import SQLite3
import SweetCookieKit
import XCTest
@testable import VibeBarCore

final class BrowserCookieImportStatusTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let secretPath = "/Users/example/Library/Cookies/Cookies.binarycookies"

    private let originalPreflight = BrowserCookieAccessGate.preflight

    /// No test here may look at the login keychain: every Safe Storage item
    /// is present and would prompt unless a test says otherwise.
    override func setUp() {
        super.setUp()
        BrowserCookieAccessGate.reset()
        BrowserCookieAccessGate.preflight = { _, _ in .interactionRequired }
        KeychainAccessGate.isDisabled = false
    }

    override func tearDown() {
        BrowserCookieAccessGate.preflight = originalPreflight
        BrowserCookieAccessGate.reset()
        super.tearDown()
    }

    private func classify(
        _ error: Error, _ browser: Browser, _ access: BrowserDataAccessProbe.Status = .readable, keyIsMissing: Bool = false
    ) -> BrowserCookieImportFailure {
        .classify(error, browser: browser, access: access, keyIsMissing: keyIsMissing)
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
            XCTAssertTrue(failure.message.contains(Browser.chrome.displayName), failure.message)
        }
        let messages = ([
            .keychainDenied(.chrome), .keychainItemMissing(.chrome), .storeUnreadable(.chrome), .dataUnusable(.chrome), .storeMissing(.chrome),
            .noSession, .noBrowser, .saveFailed
        ] as [BrowserCookieImportFailure]).map(\.message)
        // A missing key and unreadable ciphertext both prevent decryption.
        XCTAssertEqual(messages[1], L10n.Settings.Cookies.Import.undecryptable(browser: Browser.chrome.displayName))
        XCTAssertEqual(Set(messages).count, messages.count - 1)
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
        XCTAssertTrue(status.help.contains(L10n.Settings.Cookies.Import.noSession(site: "claude.ai")))
        XCTAssertFalse(status.help.contains("example"))
        XCTAssertFalse(status.help.contains("/Users"))
    }

    func testAnImportWithNothingToReadSaysSo() {
        XCTAssertEqual(BrowserCookieImportReport(access: { _ in .missing }).failures, [.noBrowser])
    }

    func testSuccessNamesTheSiteAndHidesPersonalText() {
        let status = BrowserCookieImportStatus.imported(site: "claude.ai", sourceLabel: "Google Chrome (person@example.com)")
        XCTAssertEqual(status.tone, .success)
        XCTAssertTrue(status.message.contains("claude.ai") && status.message.contains("Google Chrome"))
        XCTAssertFalse(status.message.contains("person@"))

        let unverified = BrowserCookieImportStatus.importedUnverified(
            site: "gemini.google.com", sourceLabel: "Safari",
            reason: .credentialRejected("Rejected synthetic-token-0123456789abcdef at \(secretPath)")
        )
        XCTAssertEqual(unverified.tone, .attention)
        XCTAssertFalse(unverified.message.contains("0123456789abcdef"))
        XCTAssertFalse(unverified.message.contains("/Users/example"))
    }

    /// One stored value, read under both languages: what the views keep must
    /// be the reason, so the line on screen follows a language change.
    func testAStoredFailureReadsInTheCurrentLanguage() throws {
        func inLanguage(_ language: AppLanguage, _ read: () -> String) -> String {
            let restore = AppLocalization.languageOverride
            defer { AppLocalization.languageOverride = restore }
            AppLocalization.languageOverride = language
            return read()
        }
        func check(_ read: () -> String, _ expected: () -> String, line: UInt = #line) {
            let english = inLanguage(.english, read)
            let chinese = inLanguage(.simplifiedChinese, read)
            XCTAssertNotEqual(english, chinese, line: line)
            XCTAssertEqual(english, inLanguage(.english, expected), line: line)
            XCTAssertEqual(chinese, inLanguage(.simplifiedChinese, expected), line: line)
        }

        let misc = MiscCookieResolver.AttemptedImport(
            session: nil, blockedByCooldown: [], failure: .storeUnreadable(.safari)
        ).emptyOutcome
        guard case let .browserUnreadable(failure) = misc else { return XCTFail("\(misc)") }
        check({ failure.message }, { L10n.Settings.Cookies.Import.storeUnreadable(browser: "Safari") })

        let failed = BrowserCookieImportStatus.failed(site: "claude.ai", [.noSession, .dataUnusable(.chrome)])
        check({ failed.message }, { L10n.Settings.Cookies.Import.noSession(site: "claude.ai") })

        let unverified = BrowserCookieImportStatus.importedUnverified(
            site: "gemini.google.com", sourceLabel: "Safari", reason: .needsLogin
        )
        check({ unverified.message }, { "gemini.google.com · Safari · \(L10n.Error.needsReLogin)" })

        let rejection = try XCTUnwrap(MiscManualCookieRules.rejection(for: .ollama, header: "theme=dark"))
        check({ rejection.message }, { L10n.Settings.Misc.ollamaCookieMissing })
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

    func testASignedOutMessageNamesItsSite() {
        let status = BrowserCookieImportStatus.failed(site: "grok.com", [.noSession])
        XCTAssertEqual(status.message, L10n.Settings.Cookies.Import.noSession(site: "grok.com"))
        XCTAssertEqual(status.help, status.message)
    }

    func testAMissingSafeStorageKeyIsNotARefusal() {
        let refusal = BrowserCookieError.accessDenied(browser: .chrome, details: "")
        BrowserCookieAccessGate.preflight = { _, _ in .notFound }
        let report = BrowserCookieImportReport(access: { _ in .readable })
        report.recordError(refusal, browser: .chrome)
        XCTAssertEqual(report.failures, [.keychainItemMissing(.chrome)])
        XCTAssertFalse(report.failures[0].message.contains(L10n.Settings.Muse.keychainAccessDenied))
        XCTAssertNil(BrowserCookieAccessGate.recordIfNeeded(refusal, now: now))
        XCTAssertNil(BrowserCookieAccessGate.blockedUntil(.chrome, now: now), "Nothing was refused.")

        BrowserCookieAccessGate.preflight = { _, _ in .interactionRequired }
        XCTAssertEqual(classify(refusal, .chrome), .keychainDenied(.chrome))
        XCTAssertNotNil(BrowserCookieAccessGate.recordIfNeeded(refusal, now: now))
    }

    // MARK: - Login cookies the library could not decrypt

    private let sessionKey = BrowserLoginCookies(names: ["sessionKey"])

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func run(_ sql: String, on db: OpaquePointer?) {
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private let table = "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, expires_utc INTEGER);"

    private func store(_ rows: String...) throws -> URL {
        let url = try temporaryDirectory().appendingPathComponent("Synthetic Cookies")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        run(table + rows.map { "INSERT INTO cookies VALUES (\($0));" }.joined(), on: db)
        sqlite3_close(db)
        return url
    }

    private func locked(
        _ url: URL, _ login: BrowserLoginCookies, _ domain: String, decrypted: Set<String> = []
    ) -> BrowserCookieImportReport.LockedLogin {
        BrowserCookieImportReport.lockedLogin(at: url, login: login, decrypted: decrypted, domains: [domain], now: now)
    }

    func testOnlyALiveEncryptedLoginCookieCountsAsUndecryptable() throws {
        let url = try store(
            "'.claude.ai', 'sessionKey', '', x'763130AA', 0",
            "'.grok.com', 'sso', '', x'763130AA', 1",
            "'.chatgpt.com', 'token.0', 'plain', x'', 0",
            "'gemini.google.com', 'theme', '', x'763130AA', 0",
            "'auth.example.com', 'token.1', '', x'763130AA', 0"
        )
        XCTAssertEqual(locked(url, sessionKey, "claude.ai"), .present)
        XCTAssertEqual(locked(url, sessionKey, "claude.ai", decrypted: ["sessionKey"]), .absent, "It was read; it is just no use.")
        XCTAssertEqual(locked(url, sessionKey, "claude.ai", decrypted: ["theme"]), .present, "Another cookie being readable changes nothing.")
        XCTAssertEqual(locked(url, .init(names: ["sso"]), "grok.com"), .absent, "Expired cookies are no session.")
        XCTAssertEqual(locked(url, .init(prefixes: ["token."]), "chatgpt.com"), .absent)
        XCTAssertEqual(locked(url, .init(names: ["__Secure-1PSID"]), "gemini.google.com"), .absent, "Not a login cookie.")
        XCTAssertEqual(locked(url, .init(names: ["x"], prefixes: ["token."]), ".example.com"), .present)
        XCTAssertEqual(locked(url, .init(), "gemini.google.com"), .present, "A provider without named cookies accepts any.")
    }

    func testAHostOnlyMatchesItselfAndItsSubdomains() throws {
        for (host, expected) in [
            ("claude.ai", .present), (".claude.ai", .present), ("www.Claude.ai", .present),
            ("claude.ai.example.org", .absent), ("notclaude.ai", .absent), ("ai", .absent)
        ] as [(String, BrowserCookieImportReport.LockedLogin)] {
            let url = try store("'\(host)', 'sessionKey', '', x'763130AA', 0")
            XCTAssertEqual(locked(url, sessionKey, "claude.ai"), expected, host)
        }
    }

    func testALoginStillInTheWriteAheadLogIsFound() throws {
        let url = try temporaryDirectory().appendingPathComponent("Cookies")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        run("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;" + table + "PRAGMA wal_checkpoint(TRUNCATE);", on: db)
        let checkpointed = try Data(contentsOf: url)
        run("INSERT INTO cookies VALUES ('.claude.ai', 'sessionKey', '', x'763130AA', 0);", on: db)
        XCTAssertEqual(try Data(contentsOf: url), checkpointed, "The row must be in the log only.")
        XCTAssertEqual(locked(url, sessionKey, "claude.ai"), .present)
    }

    func testAStoreThatCannotBeQueriedIsNotSignedOut() throws {
        let root = try temporaryDirectory()
        XCTAssertEqual(locked(root.appendingPathComponent("Missing"), sessionKey, "claude.ai"), .unreadable)
        let garbage = root.appendingPathComponent("Garbage")
        try Data(repeating: 0x41, count: 4096).write(to: garbage)
        XCTAssertEqual(locked(garbage, sessionKey, "claude.ai"), .unreadable)

        let url = try store("'.claude.ai', 'sessionKey', '', x'763130AA', 0")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        run("BEGIN EXCLUSIVE;", on: db)
        XCTAssertEqual(locked(url, sessionKey, "claude.ai"), .unreadable, "Locked by the browser.")
    }

    /// The whole path with a synthetic Chrome profile whose readable cookies
    /// do not include the login.
    func testAReadableSiblingCookieDoesNotHideALockedLogin() throws {
        let home = try temporaryDirectory()
        let profile = home.appendingPathComponent("Library/Application Support/Google/Chrome/Default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let url = profile.appendingPathComponent("Cookies")
        try FileManager.default.moveItem(at: try store("'.claude.ai', 'sessionKey', '', x'763130AA', 0"), to: url)
        let client = BrowserCookieClient(configuration: .init(homeDirectories: [home]))
        let found = try XCTUnwrap(client.stores(for: .chrome).first { $0.databaseURL != nil })

        func failures(_ name: String) -> [BrowserCookieImportFailure] {
            let report = BrowserCookieImportReport(access: { _ in .readable })
            let cookie = BrowserCookieRecord(
                domain: "claude.ai", name: name, path: "/", value: "synthetic", expires: nil, isSecure: true, isHTTPOnly: true
            )
            report.recordNoSession(
                in: .chrome, read: [BrowserCookieStoreRecords(store: found, records: [cookie])],
                login: ClaudeBrowserCookieImporter.loginCookies,
                domains: ClaudeBrowserCookieImporter.cookieDomains, client: client, now: now
            )
            return report.failures
        }
        XCTAssertEqual(failures("theme"), [.dataUnusable(.chrome)])
        XCTAssertEqual(failures("sessionKey"), [.noSession])
    }

    /// Runs a ChatGPT import against a synthetic Chrome profile whose cookie
    /// file is `database`, with `names` as the cookies that were readable, over
    /// an already saved header. Returns the header saved afterwards.
    private func importChatGPT(
        _ names: [String], database: URL, clicked: Bool = true
    ) throws -> (imported: Bool, saved: String, failures: [BrowserCookieImportFailure]) {
        let home = try temporaryDirectory()
        let profile = home.appendingPathComponent("Library/Application Support/Google/Chrome/Default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: database, to: profile.appendingPathComponent("Cookies"))
        let client = BrowserCookieClient(configuration: .init(homeDirectories: [home]))
        let found = try XCTUnwrap(client.stores(for: .chrome).first { $0.databaseURL != nil })
        let records = names.map {
            BrowserCookieRecord(
                domain: "chatgpt.com", name: $0, path: "/", value: "new", expires: nil, isSecure: true, isHTTPOnly: true
            )
        }
        let detection = BrowserDetection(
            homeDirectory: home.path,
            fileExists: { $0.hasSuffix(".app") || FileManager.default.fileExists(atPath: $0) }
        )
        let report = clicked ? BrowserCookieImportReport(access: { _ in .readable }) : nil
        return try SecureCookieHeaderStore.withInMemoryStoreForTesting(homeDirectory: home.path) {
            try OpenAIWebCookieStore.writeCookieHeader("\(Self.chatGPTLogin)=old", source: .browser)
            let result = try OpenAIBrowserCookieImporter.importAndStoreFromBrowsers(
                allowKeychainPrompt: true, importOrder: [.chrome], detection: detection, client: client,
                report: report, read: { _ in [BrowserCookieStoreRecords(store: found, records: records)] }
            )
            return (result != nil, try OpenAIWebCookieStore.readCookieHeader(source: .browser), report?.failures ?? [])
        }
    }

    private static let chatGPTLogin = "__Secure-next-auth.session-token"

    func testAClickedChatGPTImportWithoutTheLoginKeepsTheSavedHeader() throws {
        let garbage = try temporaryDirectory().appendingPathComponent("Garbage")
        try Data(repeating: 0x41, count: 4096).write(to: garbage)
        for (database, failure) in [
            (garbage, .storeUnreadable(.chrome)),
            (try store("'.chatgpt.com', '\(Self.chatGPTLogin)', '', x'763130AA', 0"), .dataUnusable(.chrome)),
            (try store("'.chatgpt.com', 'oai-did', '', x'763130AA', 0"), .noSession)
        ] as [(URL, BrowserCookieImportFailure)] {
            let outcome = try importChatGPT(["oai-did", "cf_clearance"], database: database)
            XCTAssertFalse(outcome.imported)
            XCTAssertEqual(outcome.saved, "\(Self.chatGPTLogin)=old")
            XCTAssertEqual(outcome.failures, [failure])
        }
    }

    func testAReadableChatGPTLoginIsSavedEvenWhenTheProbeWouldFail() throws {
        let garbage = try temporaryDirectory().appendingPathComponent("Garbage")
        try Data(repeating: 0x41, count: 4096).write(to: garbage)
        let outcome = try importChatGPT([Self.chatGPTLogin, "oai-did"], database: garbage)
        XCTAssertTrue(outcome.imported)
        XCTAssertEqual(outcome.saved, "\(Self.chatGPTLogin)=new; oai-did=new")
    }

    func testABackgroundChatGPTImportStillTakesAnyUsefulCookie() throws {
        let outcome = try importChatGPT(["oai-did"], database: try store(), clicked: false)
        XCTAssertTrue(outcome.imported)
        XCTAssertEqual(outcome.saved, "oai-did=new")
    }

    /// The other importers refuse to build a header without the login, so a
    /// clicked import has nothing to save.
    func testTheOtherImportersNeedTheirLoginCookie() {
        let others = [(name: "cf_clearance", value: "synthetic"), (name: "NID", value: "synthetic")]
        XCTAssertNil(ClaudeBrowserCookieImporter.sessionHeader(from: others))
        XCTAssertNil(GeminiBrowserCookieImporter.sessionHeader(from: others))
        XCTAssertNil(GrokBrowserCookieImporter.sessionHeader(from: others))
    }

    func testAMiscImportReportsAnUnreadableBrowser() {
        func outcome(_ failure: BrowserCookieImportFailure?) -> MiscCookieResolver.BatchImportOutcome.Result {
            MiscCookieResolver.AttemptedImport(session: nil, blockedByCooldown: [], failure: failure).emptyOutcome
        }
        XCTAssertEqual(outcome(.storeUnreadable(.safari)), .browserUnreadable(.storeUnreadable(.safari)))
        XCTAssertEqual(outcome(.dataUnusable(.chrome)), .browserUnreadable(.dataUnusable(.chrome)))
        XCTAssertEqual(outcome(.keychainItemMissing(.chrome)), .browserUnreadable(.keychainItemMissing(.chrome)))
        XCTAssertEqual(outcome(.noSession), .noSessionFound)
        XCTAssertEqual(outcome(nil), .noSessionFound)
    }
}
