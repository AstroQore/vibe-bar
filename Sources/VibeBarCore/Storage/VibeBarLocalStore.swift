import Foundation

public enum VibeBarLocalStore {
    public static let directoryName = ".vibebar"

    public static var baseDirectory: URL {
        baseDirectory(homeDirectory: RealHomeDirectory.path)
    }

    /// Explicit-home variant for stores that take a `homeDirectory:`
    /// parameter (test isolation — see AGENTS.md § 6.4).
    static func usageAuthorityPriceHistory(in base: URL) -> URL {
        base.appendingPathComponent("usage_authority_prices.json")
    }

    public static func baseDirectory(homeDirectory: String) -> URL {
        URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Erasing a missing file already satisfies the caller's request.
    static func removeItemIfPresent(at url: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return true
        } catch {
            return false
        }
    }

    private static let isTestProcess = NSClassFromString("XCTestCase") != nil

    private static let systemStoreRoot = baseDirectory(homeDirectory: RealHomeDirectory.systemPath)

    /// Tests must use a fixture home for quota paths and for file I/O through this store.
    static func allowsStoreAccess(_ url: URL) -> Bool {
        guard isTestProcess else { return true }
        return !isStorePath(url, under: systemStoreRoot)
    }

    /// Check both spellings of the store root, including a symlink at the root itself.
    static func isStorePath(_ url: URL, under storeRoot: URL) -> Bool {
        let normalized = url.standardizedFileURL
        let root = storeRoot.standardizedFileURL
        let path = normalized.path
        if path == root.path || path.hasPrefix(root.path + "/") { return true }

        let canonicalRoot = root.resolvingSymlinksInPath().path
        // Foundation may leave a symlink unresolved when the requested leaf
        // does not exist or its metadata is inaccessible. Check its ancestors too.
        var ancestor = normalized
        while ancestor.pathComponents.count > 1 {
            let canonical = ancestor.resolvingSymlinksInPath().path
            if canonical == canonicalRoot || canonical.hasPrefix(canonicalRoot + "/") {
                return true
            }
            ancestor = ancestor.deletingLastPathComponent()
        }
        return false
    }

    private static func requireStoreAccess(_ url: URL) {
        precondition(allowsStoreAccess(url), "Tests must inject a temporary Vibe Bar home")
    }

    struct QuotaPaths: Sendable {
        let base: URL

        init(base: URL) {
            requireStoreAccess(base)
            self.base = base
        }

        var apiCreditHistoryURL: URL { base.appendingPathComponent("api_credit_history.json") }
        var quotaDirectory: URL { base.appendingPathComponent("quotas", isDirectory: true) }
        var quotaAccountReadingStateURL: URL { base.appendingPathComponent("quota_account_readings.json") }
        var subscriptionHistoryURL: URL { base.appendingPathComponent("subscription_history.json") }
        var fillTimelineURL: URL { base.appendingPathComponent("fill_timeline.json") }
        var fillTimelineDatabaseURL: URL { base.appendingPathComponent("fill_timeline.sqlite3") }
        var forecastTimelineURL: URL { base.appendingPathComponent("forecast_timeline.json") }
        var forecastTimelineDatabaseURL: URL { base.appendingPathComponent("forecast_timeline.sqlite3") }
        var quotaFieldRegistryURL: URL { base.appendingPathComponent("quota_field_registry.json") }
    }

    public static var settingsURL: URL {
        baseDirectory.appendingPathComponent("settings.json")
    }

    @TaskLocal static var legacyCookieTestHome: String?

    private static var legacyCookieDirectory: URL {
        baseDirectory(homeDirectory: legacyCookieTestHome ?? RealHomeDirectory.path)
            .appendingPathComponent("cookies", isDirectory: true)
    }

    // Legacy plaintext cookie paths from short-lived builds. Current code
    // migrates these into Keychain and deletes them; do not write new cookies
    // here.
    public static var claudeCookieURL: URL {
        legacyCookieDirectory
            .appendingPathComponent("claude-web.txt")
    }

    public static var claudeWebViewCookieURL: URL {
        legacyCookieDirectory
            .appendingPathComponent("claude-webview.txt")
    }

    public static var claudeBrowserCookieURL: URL {
        legacyCookieDirectory
            .appendingPathComponent("claude-browser.txt")
    }

    public static var chatGPTChatLearningURL: URL { baseDirectory.appendingPathComponent("chatgpt_chat_learning.json") }
    public static var chatGPTChatHistoryURL: URL { baseDirectory.appendingPathComponent("chatgpt_chat_history.json") }

    /// The last good daily Codex usage breakdown per account
    /// (`CodexUsageBreakdownStore`): chatgpt.com's analytics numbers and
    /// enum keys, no credential, email or account id.
    public static var codexUsageBreakdownURL: URL {
        baseDirectory.appendingPathComponent("codex_usage_breakdown.json")
    }

    public static var openAIWebViewCookieURL: URL {
        legacyCookieDirectory
            .appendingPathComponent("openai-webview.txt")
    }

    public static var openAIBrowserCookieURL: URL {
        legacyCookieDirectory
            .appendingPathComponent("openai-browser.txt")
    }

    public static var claudeOrganizationIDURL: URL {
        legacyCookieDirectory
            .appendingPathComponent("claude-organization-id.txt")
    }

    public static var quotaDirectory: URL {
        QuotaPaths(base: baseDirectory).quotaDirectory
    }

    public static var costSnapshotDirectory: URL {
        baseDirectory.appendingPathComponent("cost_snapshots", isDirectory: true)
    }

    public static var costHistoryURL: URL {
        baseDirectory.appendingPathComponent("cost_history.json")
    }

    public static var subscriptionHistoryURL: URL {
        QuotaPaths(base: baseDirectory).subscriptionHistoryURL
    }

    /// Legacy whole-file JSON fill timeline. Imported once into
    /// `fillTimelineDatabaseURL` and removed; kept only so the migration can
    /// find it.
    public static var fillTimelineURL: URL {
        QuotaPaths(base: baseDirectory).fillTimelineURL
    }

    public static var fillTimelineDatabaseURL: URL {
        QuotaPaths(base: baseDirectory).fillTimelineDatabaseURL
    }

    /// Companion to `fillTimelineDatabaseURL`: what the pace forecast
    /// predicted at each observation, so the history chart can draw the
    /// projection that was actually shown instead of recomputing it with
    /// hindsight. The `.json` variant is the legacy file, imported once.
    public static var forecastTimelineURL: URL {
        QuotaPaths(base: baseDirectory).forecastTimelineURL
    }

    public static var forecastTimelineDatabaseURL: URL {
        QuotaPaths(base: baseDirectory).forecastTimelineDatabaseURL
    }

    /// Per-page card layout chosen in the layout editor: column ratio, the two
    /// ordered module columns, and last-known measured card heights. Kept out
    /// of `AppSettings` because render-time height measurement writes here.
    public static var pageLayoutURL: URL {
        baseDirectory.appendingPathComponent("layout.json")
    }

    /// Mini-window geometry is persisted out-of-band from `AppSettings` so a
    /// drag-to-move (which fires didMove repeatedly) doesn't rewrite the
    /// whole settings JSON or fan out through every Combine subscriber on
    /// `SettingsStore.$settings`.
    public static var miniWindowGeometryURL: URL {
        baseDirectory.appendingPathComponent("mini_window_geometry.json")
    }

    /// Per-device E-ink sync state: the digest of the payload last pushed to
    /// each Canvas API task, when the last push landed, the last error, and
    /// the read-back render URL. Its own file rather than `AppSettings`
    /// because the sync loop writes it on every pass, and every settings write
    /// fans out to every Combine subscriber.
    public static var einkStateURL: URL {
        einkStateURL(homeDirectory: RealHomeDirectory.path)
    }

    /// Explicit-home variant, for tests and demo trees.
    public static func einkStateURL(homeDirectory: String) -> URL {
        baseDirectory(homeDirectory: homeDirectory).appendingPathComponent("eink_state.json")
    }

    /// What quota alerts were already sent (`QuotaAlertStateStore`). Its own
    /// file rather than `AppSettings`: it changes on refreshes, and every
    /// settings write fans out to every subscriber.
    public static var quotaAlertStateURL: URL {
        baseDirectory.appendingPathComponent("quota_alert_state.json")
    }

    /// The Muse web app's current `fetchSubscriptionAction` server-action id,
    /// with the deployment it was found in and when. Not a secret — the id is
    /// printed in muse.ai's public JavaScript — but it changes with every
    /// deployment, and finding it again costs a scan of the app's chunks, so
    /// it is remembered across launches (`MuseAgentActionResolver`).
    public static var museAgentActionURL: URL {
        museAgentActionURL(homeDirectory: RealHomeDirectory.path)
    }

    /// Explicit-home variant, for tests.
    public static func museAgentActionURL(homeDirectory: String) -> URL {
        baseDirectory(homeDirectory: homeDirectory).appendingPathComponent("muse_agent_action.json")
    }

    /// Catalog-external quota buckets the adapters have returned on this Mac
    /// (`QuotaFieldRegistry`). Its own file for the same reason as the
    /// geometry: discovery happens on quota refreshes, and rewriting the
    /// settings blob from that path would fan out to every subscriber.
    public static var quotaFieldRegistryURL: URL {
        QuotaPaths(base: baseDirectory).quotaFieldRegistryURL
    }

    /// Non-secret workspace, Relay, and registered Probe metadata. Relay
    /// bearer credentials and Core private keys live in the credential Vault.
    public static var remoteCoreConfigURL: URL {
        baseDirectory.appendingPathComponent("remote_core.json")
    }

    /// Source-aware remote event ledger and consumer cursor. This is separate
    /// from `cost_history.json`: max-merged daily totals cannot represent
    /// multiple producers or replay safely.
    public static var remoteUsageLedgerURL: URL {
        baseDirectory.appendingPathComponent("remote_usage.sqlite3")
    }

    /// Per-request local usage ledger written by `UsageEventLedger`. Kept
    /// apart from `remote_usage.sqlite3` (other machines' facts) and from
    /// the per-file scan cache (parse results, not query-able history).
    public static var usageEventsLedgerURL: URL {
        baseDirectory.appendingPathComponent("usage_events.sqlite3")
    }

    /// Session list / full-text index written by `SessionIndexStore`. It is
    /// a derived artifact: every row can be rebuilt by re-walking the CLIs'
    /// own session logs, so deleting it costs a re-scan and nothing else.
    public static var sessionIndexURL: URL {
        baseDirectory.appendingPathComponent("session_index.sqlite3")
    }

    /// Per-file turn/step outline and stats written by
    /// `SessionStructureStore`. Derived like the session index: keyed by
    /// source path + mtime + size and rebuilt from the session logs on any
    /// mismatch, so deleting it costs a re-parse and nothing else.
    public static var sessionStructureURL: URL {
        baseDirectory.appendingPathComponent("session_structure.sqlite3")
    }

    /// `SessionIndexCompactor`'s throttle stamp: when the last maintenance
    /// pass over `session_index.sqlite3` completed and under which
    /// `SessionIndexExcerptPolicy.version`. Its own file so maintenance
    /// never rewrites the settings blob.
    /// Which `SessionIndexReparse` version has run against this index.
    public static var sessionIndexReparseStampURL: URL {
        baseDirectory.appendingPathComponent("session_index_reparse.json")
    }

    public static var sessionIndexMaintenanceStampURL: URL {
        baseDirectory.appendingPathComponent("session_index_maintenance.json")
    }

    /// Scratch directory for `SessionIndexingBounds`' head copies of
    /// oversized rollouts. Under `~/.vibebar` because that is the only
    /// directory the app writes; the compactor sweeps leftovers.
    public static var sessionIndexScratchDirectoryURL: URL {
        sessionIndexScratchDirectoryURL(homeDirectory: RealHomeDirectory.path)
    }

    /// Explicit-home variant, so a caller built around a synthetic home
    /// (tests, demo trees) never scratches in the real one.
    public static func sessionIndexScratchDirectoryURL(homeDirectory: String) -> URL {
        baseDirectory(homeDirectory: homeDirectory)
            .appendingPathComponent("session_index_scratch", isDirectory: true)
    }

    /// Skills manager registry: which skills are installed in the SSOT
    /// (`~/.agents/skills`) and how each one is materialized per agent CLI.
    /// The skill payloads themselves live in the SSOT, not here.
    public static func skillsStoreURL(homeDirectory: String = RealHomeDirectory.path) -> URL {
        baseDirectory(homeDirectory: homeDirectory).appendingPathComponent("skills.json")
    }

    /// Pre-uninstall snapshots of skill directories, so removing a skill is
    /// recoverable without going back to its origin repository.
    public static func skillBackupsDirectoryURL(homeDirectory: String = RealHomeDirectory.path) -> URL {
        baseDirectory(homeDirectory: homeDirectory)
            .appendingPathComponent("skill_backups", isDirectory: true)
    }

    public static func readData(from url: URL) throws -> Data {
        requireStoreAccess(url)
        return try Data(contentsOf: url)
    }

    public static func writeData(_ data: Data, to url: URL) throws {
        try writeData(data, to: url, base: baseDirectory)
    }

    /// Explicit-base variant for stores that take a `homeDirectory:`
    /// parameter: same atomic write and 0600 mode, but it creates
    /// `<home>/.vibebar` instead of the real-home one.
    public static func writeData(_ data: Data, to url: URL, base: URL) throws {
        requireStoreAccess(url)
        try ensureDirectory(base)
        let parent = url.deletingLastPathComponent()
        if parent.path != base.path {
            try ensureDirectory(parent)
        }
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func readString(from url: URL) throws -> String {
        let data = try readData(from: url)
        guard let string = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return string
    }

    public static func writeString(_ string: String, to url: URL) throws {
        guard let data = string.data(using: .utf8) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try writeData(data, to: url)
    }

    public static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let data = try readData(from: url)
        return try JSONDecoder().decode(type, from: data)
    }

    public static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        try writeJSON(value, to: url, base: baseDirectory)
    }

    public static func writeJSON<T: Encodable>(_ value: T, to url: URL, base: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        try writeData(data, to: url, base: base)
    }

    /// Compact (`.sortedKeys` only) variant for machine-owned caches.
    ///
    /// Deliberately a separate entry point rather than a flag on
    /// `writeJSON`: `settings.json` is a shared file that Vibe Bar and other
    /// clients both write, and `docs/contracts/settings-write-v1.md` pins it
    /// to Foundation's pretty format. Nothing a human reads or another writer
    /// diffs may come through here — only caches Vibe Bar owns end to end,
    /// where pretty printing is pure size (and therefore write time).
    public static func writeCompactJSON<T: Encodable>(_ value: T, to url: URL) throws {
        try writeCompactJSON(value, to: url, base: baseDirectory)
    }

    public static func writeCompactJSON<T: Encodable>(_ value: T, to url: URL, base: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        try writeData(data, to: url, base: base)
    }

    public static func deleteFile(at url: URL) throws {
        requireStoreAccess(url)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        try fm.removeItem(at: url)
    }

    public static func ensureBaseDirectory() throws {
        try ensureDirectory(baseDirectory)
    }

    public static func ensureDirectory(_ url: URL) throws {
        requireStoreAccess(url)
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw CocoaError(.fileWriteFileExists) }
        } else {
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    public static func safeFileComponent(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let scalars = raw.unicodeScalars.map { scalar -> Character in
            allowed.contains(scalar) ? Character(scalar) : "_"
        }
        let cleaned = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
        return cleaned.isEmpty ? "default" : cleaned
    }
}
