import Foundation
import SQLite3
import SweetCookieKit

/// Why a browser import stored nothing. Carries the browser and the category
/// only — never the library's own error text, which can hold file paths.
public enum BrowserCookieImportFailure: Equatable, Sendable {
    /// macOS refused the browser's Safe Storage key.
    case keychainDenied(Browser)
    /// The browser has no Safe Storage key at all, so no prompt was shown
    /// and there is nothing to allow.
    case keychainItemMissing(Browser)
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
        case .keychainItemMissing, .dataUnusable: 3
        case .noSession: 4
        case .storeMissing: 6
        case .noBrowser: 7
        }
    }

    public var message: String {
        switch self {
        case let .keychainDenied(browser):
            "\(browser.displayName) · \(L10n.Settings.Muse.keychainAccessDenied)"
        case let .keychainItemMissing(browser):
            "\(browser.displayName) · \(L10n.Platform.Macos.Permissions.keychain) · \(L10n.Platform.Macos.Permissions.itemMissing)"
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
        case let .keychainItemMissing(browser): "\(browser.displayName) keychain-item-missing"
        case let .storeUnreadable(browser): "\(browser.displayName) store-unreadable"
        case let .dataUnusable(browser): "\(browser.displayName) data-unusable"
        case let .storeMissing(browser): "\(browser.displayName) store-missing"
        case .noSession: "no-session"
        case .noBrowser: "no-browser"
        case .saveFailed: "save-failed"
        }
    }

    /// The message with the site it is about, for the one reason that asks
    /// the person to go somewhere.
    func message(site: String) -> String {
        self == .noSession ? "\(site) · \(message)" : message
    }

    /// - Parameters:
    ///   - access: the file-level read check for the same browser. The library
    ///     folds a permission error on a Chromium store into `loadFailed`, so
    ///     its own case cannot tell the two apart.
    ///   - keyIsMissing: whether the browser has no Safe Storage item. The
    ///     library reports that as a refusal too.
    static func classify(
        _ error: Error,
        browser: Browser,
        access: @autoclosure () -> BrowserDataAccessProbe.Status,
        keyIsMissing: @autoclosure () -> Bool
    ) -> BrowserCookieImportFailure {
        if case .accessDenied? = error as? BrowserCookieError {
            guard browser.usesKeychainForCookieDecryption else { return .storeUnreadable(browser) }
            return keyIsMissing() ? .keychainItemMissing(browser) : .keychainDenied(browser)
        }
        let access = access()
        if access == .denied || access == .partial { return .storeUnreadable(browser) }
        if case .notFound? = error as? BrowserCookieError { return .storeMissing(browser) }
        return .dataUnusable(browser)
    }
}

/// The cookies that carry a provider's login, by name.
struct BrowserLoginCookies: Equatable, Sendable {
    var names: Set<String> = []
    var prefixes: Set<String> = []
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
        record(.classify(
            error,
            browser: browser,
            access: access(browser),
            keyIsMissing: BrowserCookieAccessGate.isSafeStorageKeyMissing(for: browser)
        ))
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
        read: [BrowserCookieStoreRecords],
        login: BrowserLoginCookies,
        domains: [String],
        client: BrowserCookieClient,
        now: Date = Date()
    ) {
        switch Self.lockedLogin(in: browser, read: read, login: login, domains: domains, client: client, now: now) {
        case .present: record(.dataUnusable(browser))
        case .unreadable: record(.storeUnreadable(browser))
        case .absent: record(.noSession)
        }
    }

    enum LockedLogin: Equatable { case present, absent, unreadable }

    /// Whether `browser` holds a login cookie the library could not decrypt.
    /// It skips such a cookie silently, so its result reads as signed out
    /// even when other cookies of the site came through.
    static func lockedLogin(
        in browser: Browser,
        read: [BrowserCookieStoreRecords],
        login: BrowserLoginCookies,
        domains: [String],
        client: BrowserCookieClient,
        now: Date = Date()
    ) -> LockedLogin {
        guard browser.usesKeychainForCookieDecryption else { return .absent }
        let hosts = domains.map(normalizedHost)
        var result = LockedLogin.absent
        for url in client.stores(for: browser).compactMap(\.databaseURL) {
            let decrypted = read.filter { $0.store.databaseURL == url }.flatMap(\.records)
                .filter { record in
                    let host = normalizedHost(record.domain)
                    return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
                }
                .map(\.name)
            switch lockedLogin(at: url, login: login, decrypted: Set(decrypted), domains: domains, now: now) {
            case .present: return .present
            case .unreadable: result = .unreadable
            case .absent: break
            }
        }
        return result
    }

    private static func normalizedHost(_ domain: String) -> String {
        domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    /// Whether a Chromium store holds an unexpired encrypted login cookie for
    /// `domains` other than those already `decrypted`. Selects a constant, so
    /// no cookie value leaves SQLite. Opened read-only but not immutable: a
    /// login the browser just wrote may still be only in the write-ahead log.
    static func lockedLogin(
        at url: URL,
        login: BrowserLoginCookies,
        decrypted: Set<String> = [],
        domains: [String],
        now: Date
    ) -> LockedLogin {
        let hosts = domains.map(normalizedHost).filter { !$0.isEmpty }
        guard !hosts.isEmpty else { return .absent }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(
            url.absoluteString + "?mode=ro", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil
        ) == SQLITE_OK else { return .unreadable }
        sqlite3_busy_timeout(db, 250)

        var bindings: [String] = []
        func any(_ clause: String, _ values: [String], uses: Int = 1) -> [String] {
            values.map { value in
                bindings += Array(repeating: value, count: uses)
                return clause
            }
        }
        let host = "ltrim(lower(host_key), '.')"
        let hostClause = any("(\(host) = ? OR substr(\(host), -length(?) - 1) = '.' || ?)", hosts, uses: 3)
            .joined(separator: " OR ")
        // A provider that names no login cookie accepts any cookie of its site.
        let nameClause = (any("name = ?", login.names.sorted())
            + any("substr(name, 1, length(?)) = ?", login.prefixes.sorted(), uses: 2)).joined(separator: " OR ")
        let known = any("?", decrypted.sorted()).joined(separator: ", ")
        // Chromium counts microseconds from 1601.
        let expiry = Int64((now.timeIntervalSince1970 + 11_644_473_600) * 1_000_000)
        let sql = """
        SELECT 1 FROM cookies WHERE length(encrypted_value) > 0 AND length(value) = 0
        AND (expires_utc = 0 OR expires_utc > \(expiry)) AND (\(hostClause))
        AND (\(nameClause.isEmpty ? "1" : nameClause)) AND name NOT IN (\(known)) LIMIT 1
        """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return .unreadable }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bindings.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient) == SQLITE_OK else {
                return .unreadable
            }
        }
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return .present
        case SQLITE_DONE: return .absent
        default: return .unreadable
        }
    }
}

/// The line beside an Import button. Text is resolved when drawn, so it
/// follows a language change.
public enum BrowserCookieImportStatus: Equatable, Sendable {
    public enum Tone: Equatable, Sendable { case progress, success, attention }

    case importing
    case imported(site: String, sourceLabel: String)
    /// Stored, but the provider's live check of the session failed.
    case importedUnverified(site: String, sourceLabel: String, reason: QuotaError)
    case failed(site: String, [BrowserCookieImportFailure])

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
            "\(site) · \(Self.safe(source)) · \(Self.safe(reason.userFacingMessage))"
        case let .failed(site, failures):
            (failures.first ?? .noSession).message(site: site)
        }
    }

    /// Every reason when browsers failed differently; the message alone names
    /// only the leading one.
    public var help: String {
        guard case let .failed(site, failures) = self, failures.count > 1 else { return message }
        return failures.map { $0.message(site: site) }.joined(separator: "\n")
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
        return .failed(site: site, failures)
    }
}
