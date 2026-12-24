import Foundation
import SQLite3
import SweetCookieKit

/// Why a browser import stored nothing. Carries the browser and the category
/// only — never the library's own error text, which can hold file paths.
public enum BrowserCookieImportFailure: Equatable, Sendable {
    /// macOS refused the browser's Safe Storage key.
    case keychainDenied(Browser)
    /// The cookie store exists but this app may not read the file.
    case storeUnreadable(Browser)
    /// The store was opened but its cookies could not be parsed or decrypted.
    case dataUnusable(Browser)
    case storeMissing(Browser)
    /// A browser was read and holds no signed-in session for the site.
    case noSession
    /// No selected browser is installed with a cookie store.
    case noBrowser
    /// A session was found, but writing it to the Keychain failed.
    case saveFailed

    /// Which reason leads when several browsers failed differently. Safari's
    /// file permission ranks below "no session": Safari is always probed, and
    /// someone signed out of Chrome should not be sent to fix Safari.
    var rank: Int {
        switch self {
        case .saveFailed: 0
        case .keychainDenied: 1
        case let .storeUnreadable(browser): browser == .safari ? 5 : 2
        case .dataUnusable: 3
        case .noSession: 4
        case .storeMissing: 6
        case .noBrowser: 7
        }
    }

    public var message: String {
        switch self {
        case let .keychainDenied(browser):
            "\(browser.displayName) · \(L10n.Settings.Muse.keychainAccessDenied)"
        case let .storeUnreadable(browser):
            "\(browser.displayName) · \(L10n.Settings.Browsers.cookieStoreUnavailable)"
        case let .dataUnusable(browser):
            "\(browser.displayName) · \(L10n.Settings.RouteHealth.invalidCookie)"
        case let .storeMissing(browser):
            "\(browser.displayName) · \(L10n.Settings.Browsers.missing)"
        case .noSession: L10n.Onboarding.Cookies.signInFirst
        case .noBrowser: L10n.Settings.Browsers.none
        case .saveFailed: L10n.Error.keychainSave
        }
    }

    /// Fixed category name for the log.
    var logName: String {
        switch self {
        case let .keychainDenied(browser): "\(browser.displayName) keychain-denied"
        case let .storeUnreadable(browser): "\(browser.displayName) store-unreadable"
        case let .dataUnusable(browser): "\(browser.displayName) data-unusable"
        case let .storeMissing(browser): "\(browser.displayName) store-missing"
        case .noSession: "no-session"
        case .noBrowser: "no-browser"
        case .saveFailed: "save-failed"
        }
    }

    /// - Parameter access: the file-level read check for the same browser.
    ///   The library folds a permission error on a Chromium store into
    ///   `loadFailed`, so its own case cannot tell the two apart.
    static func classify(
        _ error: Error,
        browser: Browser,
        access: @autoclosure () -> BrowserDataAccessProbe.Status
    ) -> BrowserCookieImportFailure {
        if case .accessDenied? = error as? BrowserCookieError {
            return browser.usesKeychainForCookieDecryption ? .keychainDenied(browser) : .storeUnreadable(browser)
        }
        let access = access()
        if access == .denied || access == .partial { return .storeUnreadable(browser) }
        if case .notFound? = error as? BrowserCookieError { return .storeMissing(browser) }
        return .dataUnusable(browser)
    }
}

/// Collects what went wrong during one import the user asked for. Background
/// imports pass none, so the extra file checks run only after a click.
public final class BrowserCookieImportReport: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [BrowserCookieImportFailure] = []
    private let access: @Sendable (Browser) -> BrowserDataAccessProbe.Status

    public init(
        access: @escaping @Sendable (Browser) -> BrowserDataAccessProbe.Status = {
            BrowserDataAccessProbe().check($0)
        }
    ) {
        self.access = access
    }

    /// Every distinct reason, the most useful one first. Never empty.
    public var failures: [BrowserCookieImportFailure] {
        let all = lock.withLock { recorded }
        guard !all.isEmpty else { return [.noBrowser] }
        return all.enumerated()
            .sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
            .map(\.element)
    }

    public func record(_ failure: BrowserCookieImportFailure) {
        lock.withLock {
            if !recorded.contains(failure) { recorded.append(failure) }
        }
    }

    func recordError(_ error: Error, browser: Browser) {
        record(.classify(error, browser: browser, access: access(browser)))
    }

    /// Browsers the walk never reached because macOS hides their data: the
    /// detection step then sees no profile and drops them without an error.
    func recordHidden(in order: [Browser], detection: BrowserDetection) {
        for browser in order where detection.isAppInstalled(browser) && !detection.isCookieSourceAvailable(browser) {
            if access(browser) == .denied { record(.storeUnreadable(browser)) }
        }
    }

    /// The browser was read but yielded no usable session.
    func recordNoSession(
        in browser: Browser,
        foundCookies: Bool,
        domains: [String],
        client: BrowserCookieClient,
        now: Date = Date()
    ) {
        // The library skips a cookie it cannot decrypt, so a store whose
        // cookies are all undecryptable reads as an empty one.
        let undecryptable = !foundCookies && client.stores(for: browser).contains {
            guard browser.usesKeychainForCookieDecryption, let url = $0.databaseURL else { return false }
            return Self.hasEncryptedCookies(at: url, domains: domains, now: now)
        }
        record(undecryptable ? .dataUnusable(browser) : .noSession)
    }

    /// Whether a Chromium store holds an unexpired encrypted cookie for
    /// `domains`. Reads a count and nothing else; opened read-only and
    /// immutable, so the browser's files are neither locked nor written.
    static func hasEncryptedCookies(at url: URL, domains: [String], now: Date) -> Bool {
        guard !domains.isEmpty else { return false }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let uri = url.absoluteString + "?immutable=1"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return false }
        let hosts = domains.map { _ in "instr(host_key, ?) > 0" }.joined(separator: " OR ")
        let sql = """
        SELECT 1 FROM cookies WHERE length(encrypted_value) > 0 AND length(value) = 0
        AND (expires_utc = 0 OR expires_utc > ?) AND (\(hosts)) LIMIT 1
        """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return false }
        // Chromium counts microseconds from 1601.
        sqlite3_bind_int64(statement, 1, Int64((now.timeIntervalSince1970 + 11_644_473_600) * 1_000_000))
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, domain) in domains.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 2), domain, -1, transient)
        }
        return sqlite3_step(statement) == SQLITE_ROW
    }
}

/// The line beside an Import button. Text is resolved when drawn, so it
/// follows a language change.
public enum BrowserCookieImportStatus: Equatable, Sendable {
    public enum Tone: Equatable, Sendable { case progress, success, attention }

    case importing
    case imported(site: String, sourceLabel: String)
    /// Stored, but the provider's live check of the session failed.
    case importedUnverified(site: String, sourceLabel: String, reason: String)
    case failed([BrowserCookieImportFailure])

    public var tone: Tone {
        switch self {
        case .importing: .progress
        case .imported: .success
        case .importedUnverified, .failed: .attention
        }
    }

    public var message: String {
        switch self {
        case .importing: L10n.Onboarding.Cookies.importing
        case let .imported(site, source):
            "\(site) · \(Self.safe(source)) · \(L10n.Onboarding.Cookies.saved)"
        case let .importedUnverified(site, source, reason):
            "\(site) · \(Self.safe(source)) · \(Self.safe(reason))"
        case let .failed(failures):
            (failures.first ?? .noSession).message
        }
    }

    /// Every reason when browsers failed differently; the message alone names
    /// only the leading one.
    public var help: String {
        guard case let .failed(failures) = self, failures.count > 1 else { return message }
        return failures.map(\.message).joined(separator: "\n")
    }

    /// Browser profile names and provider messages come from outside: tokens,
    /// e-mail addresses and home-directory names are taken out before display.
    static func safe(_ text: String) -> String {
        var out = text
        for (pattern, replacement) in [
            (#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+"#, "***"),
            (#"/Users/[^/\s]+"#, "~")
        ] {
            out = out.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return SafeLog.sanitize(out)
    }

    /// The failure status for a finished import, logged by category.
    public static func failure(site: String, report: BrowserCookieImportReport) -> BrowserCookieImportStatus {
        let failures = report.failures
        SafeLog.warn("Browser cookie import for \(site) stored nothing: "
            + SafeLog.sanitize(failures.map(\.logName).joined(separator: ", ")))
        return .failed(failures)
    }
}
