import Foundation

/// Resolves the active pricing data set with a strict precedence:
///
///  1. **Cache** at `~/.vibebar/pricing_cache.json` — populated by
///     `MultiSourcePricingRefresher` when remote catalogs are merged.
///  2. **Bundled** `pricing.json` shipped in `Bundle.module` (the
///     copy that lives alongside the source).
///  3. **Hardcoded** in-code fallback (`PricingHardcoded.fallback`) —
///     covers test targets that don't ship `Bundle.module` and the
///     pathological case where the bundle resource is missing on
///     disk at runtime.
///
/// The resolved data set is loaded lazily on first read and then held
/// stable until `reloadIfChanged()` swaps it. The refresher mutates
/// the on-disk cache asynchronously; `CostUsageService` re-adopts it
/// at the start of each `refreshAll()` pass — a pass boundary, before
/// any scan begins — so the table never changes inside a single
/// `CostUsageScanner` aggregation but new model rates still land
/// without an app relaunch.
public enum PricingResolver {
    /// Override hook for tests. When set, `active` returns this
    /// instead of reading the cache / bundle. Reset to `nil` in the
    /// `tearDown` of any suite that touches it.
    public static var testOverride: PricingDataSet?

    /// Debug builds only: `VIBEBAR_TEST_IGNORE_PRICING_CACHE=1` makes the
    /// account's own home resolve as a machine with no refreshed cache does
    /// (bundled table, then the hardcoded floor), so the test suite can be
    /// run the way CI sees it on a machine whose home holds a fresher
    /// catalog. Caches under any other home — the tests' temp homes — still
    /// load.
    static var ignoresCacheForTesting: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["VIBEBAR_TEST_IGNORE_PRICING_CACHE"] == "1"
        #else
        false
        #endif
    }

    /// Guards `loadedState`. `active` is read from detached cost-scan
    /// tasks while `reloadIfChanged` swaps on the main actor — the
    /// previous `static let` got its thread safety from the runtime's
    /// one-time initialization, a mutable table needs a real lock.
    private static let stateLock = NSLock()
    private static var loadedState: PricingDataSet?

    #if DEBUG
    @TaskLocal static var authorityProjectionTable: PricingDataSet?
    private static var authorityPriceGeneration: UInt64 = 0

    static func authorityPriceSnapshot() -> (table: PricingDataSet, generation: UInt64) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (testOverride ?? loadActiveUnderLock(), authorityPriceGeneration)
    }

    static func withAuthorityPriceGeneration<T>(_ generation: UInt64, _ body: () throws -> T) throws -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard authorityPriceGeneration == generation else { throw SyncProtocolError("usage_claim_changed") }
        return try body()
    }
    #endif

    public static var active: PricingDataSet {
        #if DEBUG
        if let authorityProjectionTable { return authorityProjectionTable }
        #endif
        if let testOverride { return testOverride }
        stateLock.lock()
        defer { stateLock.unlock() }
        return loadActiveUnderLock()
    }

    private static func loadActiveUnderLock() -> PricingDataSet {
        if let loadedState { return loadedState }
        let resolved = resolveForProcess(homeDirectory: RealHomeDirectory.path)
        loadedState = resolved
        return resolved
    }

    /// True inside a test process (XCTest is loaded). There, a test that
    /// sets no `testOverride` resolves against the built-in table instead
    /// of whatever `~/.vibebar/pricing_cache.json` this Mac happens to hold,
    /// so no result depends on the machine running it. A test that wants the
    /// cache path passes its own temporary home.
    static let ignoresRealHomeCache: Bool = NSClassFromString("XCTestCase") != nil

    /// The table that ships with the app: the bundled catalog, else the
    /// hard-coded floor.
    static var builtIn: PricingDataSet { loadBundled() ?? PricingHardcoded.fallback }

    /// `resolve(homeDirectory:)`, except that a test process never reads the
    /// real home's cache.
    static func resolveForProcess(homeDirectory: String) -> PricingDataSet {
        if ignoresRealHomeCache, homeDirectory == RealHomeDirectory.path { return builtIn }
        return resolve(homeDirectory: homeDirectory)
    }

    /// Stable content identity for the complete active pricing table.
    ///
    /// The usage ledger persists costs, not just tokens. A session file can
    /// therefore be byte-identical while its correct cost changes after a
    /// catalog refresh or local override. The ledger records this revision
    /// and retries previously unpriced rows when it changes.
    static var activeRevision: String { revision(of: active) }

    static func revision(of dataSet: PricingDataSet) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(dataSet),
              let object = try? JSONSerialization.jsonObject(with: encoded),
              let data = try? JSONSerialization.data(
                  withJSONObject: costRevisionObject(object),
                  options: [.sortedKeys]
              )
        else {
            return "pricing-v1-\(dataSet.schemaVersion)-\(dataSet.calculationVersion)"
        }
        return PrivacyPreservingHash.fileComponent(
            prefix: "pricing-v1",
            rawValue: String(decoding: data, as: UTF8.self)
        )
    }

    /// Strip catalog presentation/freshness metadata that cannot change a
    /// request's cost. A daily `updatedAt` refresh or a display-label edit
    /// must not make the ledger revisit its historical unpriced rows.
    private static func costRevisionObject(_ value: Any) -> Any {
        if let dictionary = value as? [String: Any] {
            let ignored = Set(["updatedAt", "displayName", "displayLabel"])
            return dictionary.reduce(into: [String: Any]()) { result, entry in
                guard !ignored.contains(entry.key) else { return }
                result[entry.key] = costRevisionObject(entry.value)
            }
        }
        if let array = value as? [Any] {
            return array.map(costRevisionObject)
        }
        return value
    }

    /// Test-friendly entry point. Production code path goes through
    /// `active` which uses the real home directory.
    public static func resolve(homeDirectory: String) -> PricingDataSet {
        let skipsCache = ignoresCacheForTesting && homeDirectory == RealHomeDirectory.systemPath
        if !skipsCache, let cached = loadCache(homeDirectory: homeDirectory) {
            return cached
        }
        if let bundled = loadBundled() {
            return bundled
        }
        return PricingHardcoded.fallback
    }

    /// Re-runs the cache → bundle → hardcoded resolution and swaps the
    /// active table when the result differs from the one currently
    /// loaded. Returns `true` only on a content swap (the first load of
    /// the process is not a change). Call at aggregation-pass
    /// boundaries only — `CostUsageService.refreshAll()` does — so any
    /// single cost scan computes against one consistent table. No-op
    /// while `testOverride` is set, keeping service-level tests pinned
    /// to their injected rates.
    @discardableResult
    public static func reloadIfChanged(homeDirectory: String = RealHomeDirectory.path) -> Bool {
        guard testOverride == nil else { return false }
        let fresh = resolveForProcess(homeDirectory: homeDirectory)
        stateLock.lock()
        defer { stateLock.unlock() }
        let changed = loadedState != nil && loadedState != fresh
        #if DEBUG
        if changed { authorityPriceGeneration &+= 1 }
        #endif
        loadedState = fresh
        return changed
    }

    /// Test hook: drop the loaded table so the next `active` read
    /// re-resolves from disk. Keeps reload tests from leaking a temp
    /// home's pricing into later suites.
    static func forgetCachedStateForTests() {
        stateLock.lock()
        defer { stateLock.unlock() }
        loadedState = nil
    }

    public static func cacheFileURL(homeDirectory: String) -> URL {
        URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(VibeBarLocalStore.directoryName, isDirectory: true)
            .appendingPathComponent("pricing_cache.json")
    }

    static func loadCache(homeDirectory: String) -> PricingDataSet? {
        let url = cacheFileURL(homeDirectory: homeDirectory)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size > 0, size <= PricingDataSet.maxBytes,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(PricingDataSet.self, from: data),
              decoded.schemaVersion == PricingDataSet.currentSchemaVersion
        else { return nil }
        // A cache written before a family existed decodes it as empty; the
        // bundled floor answers for it until the next rebuild writes it out.
        return decoded.fillingEmptyAddedFamilies(from: loadBundled() ?? PricingHardcoded.fallback)
    }

    static func loadBundled() -> PricingDataSet? {
        guard let url = bundledPricingURL(),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(PricingDataSet.self, from: data),
              decoded.schemaVersion == PricingDataSet.currentSchemaVersion
        else { return nil }
        return decoded
    }

    /// SwiftPM's generated `Bundle.module` accessor only knows the absolute
    /// build directory and a bundle next to `Bundle.main.bundleURL`. Neither
    /// location is valid after the executable is installed in a signed macOS
    /// app: the CI build directory is gone, while non-Contents files make
    /// codesign reject the app. The packaging script therefore embeds the
    /// generated resource bundle in the conventional Resources directory.
    private static func bundledPricingURL() -> URL? {
        if let resourcesURL = Bundle.main.resourceURL {
            let embeddedBundleURL = resourcesURL
                .appendingPathComponent("VibeBar_VibeBarCore.bundle", isDirectory: true)
            if let embeddedBundle = Bundle(url: embeddedBundleURL),
               let url = embeddedBundle.url(
                   forResource: "pricing",
                   withExtension: "json"
               )
            {
                return url
            }
        }
        return Bundle.module.url(forResource: "pricing", withExtension: "json")
    }
}
