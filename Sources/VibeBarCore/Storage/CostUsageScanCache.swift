import Foundation

/// Per-source scan projection. Production scans read and write one source
/// at a time through SQLite. Detached values are used for legacy fixtures.
public struct CostUsageScanCache: Codable {
    public enum PathRole: String, Codable, Sendable {
        case parent
        case subagent
    }

    /// One scanned event, ready to feed straight into the aggregator.
    /// For Codex this is a delta-resolved record; for Claude it's a per
    /// assistant-message usage line.
    public struct ParsedEvent: Codable, Sendable {
        public let date: Date
        public let model: String
        /// Optional provider-native alias used only when `model` is an
        /// unresolved opaque identifier. AntiGravity keeps its field-19
        /// router alias here until the field-20 enum gains a learned label.
        public let modelFallback: String?
        public let input: Int
        public let output: Int
        public let cache: Int
        public let cacheCreation: Int?
        public let sessionId: String?
        public let messageId: String?
        public private(set) var nativeIdentity: UsageNativeIdentity?
        /// A log header's session ID when the local ledger historically omitted it.
        public let nativeSessionId: String?
        public let requestId: String?
        public let isSidechain: Bool?
        public let pathRole: PathRole?
        public let sourceKey: String?
        /// The tier used for costing. Claude writes `message.usage.speed`.
        /// Codex prefers request/turn metadata;
        /// legacy rollouts may infer it from the current config (`default`
        /// when absent). It is not proof of the original request's tier.
        public let serviceTier: String?
        /// Local harness that produced this event — the CLI / app, not the
        /// company and not the quota SubProvider. `nil` only for entries
        /// cached before the harness dimension existed; consumers fall back
        /// to `Harness.defaultHarness(for:)`.
        public let harness: Harness?
        /// Canonical local project directory for this request when the
        /// harness records one. Kept as a path (rather than a display label)
        /// so worktree aliases can be folded into the owning repository and
        /// same-named projects in different directories remain distinct.
        public let projectPath: String?
        /// When the request behind this event went out, produced its first
        /// content block, and finished — read from the log's own line
        /// timestamps (`UsageRequestTiming`). Stored as millisecond offsets
        /// from `date` to keep the cache small; `nil` for harnesses whose
        /// log carries no per-request timing, and for entries cached before
        /// it existed.
        private let timing: UsageRequestTimingOffsets?
        /// What the harness itself says this request cost, in USD — Grok
        /// Build's `turn_completed.usage.modelUsage[*].costUsdTicks`. When
        /// set it is the event's cost and the price table is not consulted;
        /// the usage ledger marks such rows so a pricing revision never
        /// overwrites them. `nil` for every harness that reports no cost.
        public let reportedCostUSD: Double?
        /// The one-hour part of `cacheCreation` (Claude's
        /// `usage.cache_creation.ephemeral_1h_input_tokens`), billed at a
        /// higher rate than a five-minute write. `nil` when the log has no
        /// split — every write is then a five-minute one.
        public let cacheCreation1h: Int?
        /// Whether the request succeeded, when the harness says so; `nil` =
        /// unknown. A failed request carries no tokens.
        public let requestStatus: UsageRequestStatus?

        private enum CodingKeys: String, CodingKey {
            case date, model, modelFallback, input, output, cache, cacheCreation
            case sessionId, messageId, requestId, isSidechain, pathRole, sourceKey
            case serviceTier, harness, projectPath
            case timing = "rt"
            case reportedCostUSD = "rc"
            case cacheCreation1h = "c1h"
            case requestStatus = "st"
            case nativeIdentity = "ni"
            case nativeSessionId = "ns"
        }

        public init(
            date: Date,
            model: String,
            modelFallback: String? = nil,
            input: Int,
            output: Int,
            cache: Int,
            cacheCreation: Int? = nil,
            sessionId: String? = nil,
            messageId: String? = nil,
            requestId: String? = nil,
            isSidechain: Bool? = nil,
            pathRole: PathRole? = nil,
            sourceKey: String? = nil,
            serviceTier: String? = nil,
            harness: Harness? = nil,
            projectPath: String? = nil,
            requestStartedAt: Date? = nil,
            firstBlockAt: Date? = nil,
            completedAt: Date? = nil,
            reportedCostUSD: Double? = nil,
            cacheCreation1h: Int? = nil,
            requestStatus: UsageRequestStatus? = nil,
            nativeIdentity: UsageNativeIdentity? = nil,
            nativeSessionId: String? = nil
        ) {
            self.date = date
            self.cacheCreation1h = cacheCreation1h.map { max(0, $0) }
            self.requestStatus = requestStatus
            self.reportedCostUSD = reportedCostUSD.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            self.model = model
            self.modelFallback = modelFallback
            self.input = input
            self.output = output
            self.cache = cache
            self.cacheCreation = cacheCreation
            self.sessionId = sessionId
            self.messageId = messageId
            self.nativeIdentity = nativeIdentity
            self.nativeSessionId = nativeSessionId
            self.requestId = requestId
            self.isSidechain = isSidechain
            self.pathRole = pathRole
            self.sourceKey = sourceKey
            self.serviceTier = serviceTier
            self.harness = harness
            self.projectPath = projectPath
            let checked = UsageRequestTiming.sanitized(
                start: requestStartedAt, firstBlock: firstBlockAt, completed: completedAt
            )
            self.timing = UsageRequestTimingOffsets(
                start: checked.start,
                firstBlock: checked.firstBlock,
                completed: checked.completed,
                relativeTo: date
            )
        }

        /// When the request went out: the last conversation line written
        /// before its response. See `UsageRequestTiming`.
        public var requestStartedAt: Date? { timing.flatMap { $0.date($0.start, relativeTo: date) } }
        /// When the response's first content block was written.
        public var firstBlockAt: Date? { timing.flatMap { $0.date($0.firstBlock, relativeTo: date) } }
        /// When the response's last block (or Codex `token_count`) was written.
        public var completedAt: Date? { timing.flatMap { $0.date($0.completed, relativeTo: date) } }

        /// Start to completion, in whole milliseconds.
        public var durationMs: Int64? { timing.flatMap { $0.span(from: $0.start, to: $0.completed) } }
        /// Start to first block, in whole milliseconds — an upper bound on
        /// the time to first token.
        public var firstTokenMs: Int64? { timing.flatMap { $0.span(from: $0.start, to: $0.firstBlock) } }

        func withNativeIdentity(_ identity: UsageNativeIdentity?) -> ParsedEvent {
            var event = self
            event.nativeIdentity = identity
            return event
        }

        /// The same event with the request's timing attached.
        public func withTiming(requestStartedAt: Date?, firstBlockAt: Date?, completedAt: Date?) -> ParsedEvent {
            ParsedEvent(
                date: date,
                model: model,
                modelFallback: modelFallback,
                input: input,
                output: output,
                cache: cache,
                cacheCreation: cacheCreation,
                sessionId: sessionId,
                messageId: messageId,
                requestId: requestId,
                isSidechain: isSidechain,
                pathRole: pathRole,
                sourceKey: sourceKey,
                serviceTier: serviceTier,
                harness: harness,
                projectPath: projectPath,
                requestStartedAt: requestStartedAt,
                firstBlockAt: firstBlockAt,
                completedAt: completedAt,
                reportedCostUSD: reportedCostUSD,
                cacheCreation1h: cacheCreation1h,
                requestStatus: requestStatus,
                nativeIdentity: nativeIdentity,
                nativeSessionId: nativeSessionId
            )
        }
    }

    public struct FileEntry: Codable, Sendable {
        public let mtime: Date
        public let size: Int64
        public let events: [ParsedEvent]
        public var usageParserVersion: Int? = nil
        /// Completed files survive an interrupted parser migration. The
        /// cache-wide stamp still requires a complete directory pass.
        var rolloutVersion: Int? = nil
        /// A partial scan can cache corrected events before history accepts
        /// the replacement. Keep the old days with their source across retries.
        var movedUsage: StepDateReceipt? = nil
    }

    struct Header: Codable, Equatable {
        var schemaVersion: Int
        var retentionDays: Int?
        var antigravityDBParserVersion: Int?
        var codexParserVersion: Int?
        var parserVersion: Int?
        // Gemini telemetry stays suppressed even after the chat file vanishes.
        var coveredSessions: [String]?
        // A repaired or missing generation cannot establish an empty set.
        var geminiCoverageLost: Bool?
        var importedLegacy: LegacyScanCacheJSON.Generation?
        // Coverage of today's sources cannot prove which older events damage hid.
        var historyEvidenceLost: Bool?

        init(schemaVersion: Int, retentionDays: Int?) {
            self.schemaVersion = schemaVersion
            self.retentionDays = retentionDays
        }
    }

    private var header: Header
    private var detachedEntries: [String: FileEntry]?
    private var database: CostUsageScanCacheDatabase?
    private var recoveredDamage = false
    private var recordedCacheWitness = true
    var canCompleteScan: Bool {
        guard let database else { return false }
        return !recoveredDamage && !database.recoveredDamage
            && database.isUsable && !database.checkpointFailed
    }

    var hasTrustedGeminiCoverage: Bool {
        guard recordedCacheWitness, let database else { return false }
        return database.isUsable && !database.checkpointFailed && header.geminiCoverageLost != true
    }

    var allowsHistoryReplacement: Bool {
        guard recordedCacheWitness, header.historyEvidenceLost != true, let database else { return false }
        return !database.hasHistoricalLoss() && database.isUsable
    }

    public var schemaVersion: Int { header.schemaVersion }
    public var retentionDays: Int? { header.retentionDays }
    public var antigravityDBParserVersion: Int? {
        get { header.antigravityDBParserVersion }
        set { updateHeader { $0.antigravityDBParserVersion = newValue } }
    }
    public var codexParserVersion: Int? {
        get { header.codexParserVersion }
        set { updateHeader { $0.codexParserVersion = newValue } }
    }
    public var parserVersion: Int? {
        get { header.parserVersion }
        set { updateHeader { $0.parserVersion = newValue } }
    }
    public var coveredSessions: [String]? {
        get { header.coveredSessions }
        set { updateHeader { $0.coveredSessions = newValue } }
    }

    public private(set) var dirty = false

    // Legacy Codable support and fixture inspection. The scanner uses keyed
    // lookups exclusively and never materializes this dictionary.
    var entries: [String: FileEntry] {
        if let detachedEntries { return detachedEntries }
        return Dictionary(uniqueKeysWithValues: (database?.keys() ?? []).compactMap { key in
            entry(forKey: key).map { (key, $0) }
        })
    }

    public init(
        entries: [String: FileEntry] = [:],
        retentionDays: Int? = nil,
        schemaVersion: Int = Self.currentSchemaVersion,
        antigravityDBParserVersion: Int? = nil,
        codexParserVersion: Int? = nil,
        parserVersion: Int? = nil
    ) {
        header = Header(
            schemaVersion: schemaVersion,
            retentionDays: retentionDays.map(CostDataSettings.normalizedRetentionDays)
        )
        header.antigravityDBParserVersion = antigravityDBParserVersion
        header.codexParserVersion = codexParserVersion
        header.parserVersion = parserVersion
        detachedEntries = entries
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, entries }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.schemaVersion) {
            header = try Header(from: decoder)
        } else {
            header = Header(schemaVersion: 1, retentionDays: nil)
        }
        detachedEntries = try c.decode([String: FileEntry].self, forKey: .entries)
    }

    public func encode(to encoder: Encoder) throws {
        try header.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entries, forKey: .entries)
    }

    private mutating func updateHeader(_ update: (inout Header) -> Void) {
        let previous = header
        update(&header)
        dirty = dirty || previous != header
    }

    private func entry(forKey key: String) -> FileEntry? {
        if let detachedEntries { return detachedEntries[key] }
        return database?.entry(key)
    }

    private mutating func setEntry(_ entry: FileEntry?, forKey key: String) {
        if detachedEntries != nil {
            detachedEntries?[key] = entry
        } else {
            database?.setEntry(entry, key: key)
        }
        dirty = true
    }

    public mutating func reusable(for path: String, mtime: Date, size: Int64) -> [ParsedEvent]? {
        reusableEntry(for: path, mtime: mtime, size: size)?.events
    }

    mutating func reusableEntry(
        for path: String, mtime: Date, size: Int64, projection: UsageIdentityProjection? = nil
    ) -> FileEntry? {
        let key = Self.entryKey(for: path)
        // New databases contain only hashed keys. The detached legacy
        // representation still accepts old plain-path fixtures.
        if let legacy = detachedEntries?[path] {
            if detachedEntries?[key] == nil { setEntry(legacy, forKey: key) }
            setEntry(nil, forKey: path)
        }
        let entry = autoreleasepool {
            if let detachedEntries { return detachedEntries[key] }
            return database?.entry(key, matching: (mtime, size))
        }
        guard let entry, entry.size == size, abs(entry.mtime.timeIntervalSince(mtime)) <= 1 else { return nil }
        if let projection, (entry.usageParserVersion ?? 1) < projection.version,
           entry.events.contains(where: { $0.date >= projection.detailSince }) {
            return nil
        }
        return entry
    }

    /// Preserve stale provider results when local parsing or an RPC is unavailable.
    public func lastKnownEvents(for path: String) -> [ParsedEvent]? {
        entry(forKey: Self.entryKey(for: path))?.events
    }

    func movedUsage(forKey key: String) -> StepDateReceipt? {
        database?.entryMetadata(key)?.movedUsage ?? detachedEntries?[key]?.movedUsage
    }

    public mutating func store(
        _ events: [ParsedEvent], for path: String, mtime: Date, size: Int64,
        usageParserVersion: Int? = nil, rolloutVersion: Int? = nil
    ) {
        let key = Self.entryKey(for: path)
        // Carry forward only metadata. In particular, a reparse need not
        // decode the previous events just to preserve their parser version.
        let previous = detachedEntries?[key]
        let metadata = database?.entryMetadata(key)
        setEntry(FileEntry(
            mtime: mtime, size: size, events: events,
            usageParserVersion: usageParserVersion ?? metadata?.usageParserVersion ?? previous?.usageParserVersion,
            rolloutVersion: rolloutVersion,
            movedUsage: metadata?.movedUsage ?? previous?.movedUsage
        ), forKey: key)
    }

    mutating func setMovedUsage(_ receipt: StepDateReceipt, forKey key: String) {
        if var entry = detachedEntries?[key] {
            entry.movedUsage = receipt
            setEntry(entry, forKey: key)
        } else {
            database?.setMovedUsage(receipt, key: key)
            dirty = true
        }
    }

    public mutating func prune(known: Set<String>) {
        prune(known: known, cutoff: nil)
    }

    mutating func prune(known: Set<String>, cutoff: Date?) {
        let knownKeys = Set(known.map(Self.entryKey(for:)))
        let protectLegacy = header.historyEvidenceLost == true
        let keys = detachedEntries.map { Array($0.keys) }
            ?? (protectLegacy ? database?.discardableKeys() : database?.keys()) ?? []
        for key in keys where !knownKeys.contains(key) {
            setEntry(nil, forKey: key)
        }
        guard protectLegacy, let database else { return }
        let unseen = database.legacyKeys().filter { !knownKeys.contains($0) }
        if database.expireLegacyEntries(unseen, before: cutoff) { dirty = true }
    }

    public static func entryKey(for path: String) -> String {
        PrivacyPreservingHash.fileComponent(prefix: "path-v1", rawValue: path)
    }

    /// v3 adds `ParsedEvent.serviceTier` (Claude fast-tier billing) and
    /// fast-multiplier cost semantics; bumping forces a one-time
    /// re-parse so historical events pick up the new field.
    /// v4 fixes the AntiGravity `.db` decoder re-summing the cumulative
    /// cache-read counter per turn; bumping forces a re-parse so cached
    /// events drop the inflated cache tokens.
    /// v5 adds `ParsedEvent.harness`. Codex is the reason it has to be a
    /// global bump rather than a defaulted field: a rollout's harness is
    /// decided by its `session_meta.originator`, which only a fresh parse
    /// can read, so ChatGPT Desktop sessions stay mislabelled "Codex" until
    /// their cache entry is thrown away. AntiGravity `.pb` cascades lose
    /// their cached RPC result on this one bump and re-fetch the next time
    /// the language server is reachable; ledger rows already ingested from
    /// them are untouched.
    /// v6 re-parses again after the Codex originator rule was corrected
    /// (`Codex Desktop` is Codex; only `codex_work_desktop` is ChatGPT
    /// Work). Cached v5 events carry the wrong stamp, and the reusable-cache
    /// path replays them without re-reading `originator`, so the ledger's
    /// `harness_v2` fixup would be undone on the next scan unless the cache
    /// is invalidated with it.
    /// v7 adds `ParsedEvent.projectPath`. Codex and Claude both stamp their
    /// cwd in the transcript, but a warm v6 cache never re-opens that header;
    /// invalidate once so the project dashboard is populated immediately.
    /// v8 preserves Codex request/turn service tiers and the configured
    /// fallback used for legacy rollouts, so ledger repricing keeps that tier.
    /// v9 adds `ParsedEvent`'s request timing (`"rt"`). It is read from the
    /// timestamps of lines a warm v8 cache never kept — the prompt before a
    /// Claude response, the tool output before a Codex one — so only a fresh
    /// parse can supply it, and the ledger re-ingests from that parse.
    public static let currentSchemaVersion = 9

    private static func cacheDirectory(homeDirectory: String) -> URL {
        // An isolated replay may read original logs for stable source keys.
        let root = DemoMode.isEnabled && homeDirectory == RealHomeDirectory.systemPath
            ? RealHomeDirectory.path : homeDirectory
        return URL(fileURLWithPath: root)
            .appendingPathComponent(VibeBarLocalStore.directoryName, isDirectory: true)
            .appendingPathComponent("scan_cache", isDirectory: true)
    }

    public static func fileURL(homeDirectory: String, tool: ToolType) -> URL {
        cacheDirectory(homeDirectory: homeDirectory).appendingPathComponent("\(tool.rawValue).sqlite3")
    }

    static func legacyFileURL(homeDirectory: String, tool: ToolType) -> URL {
        cacheDirectory(homeDirectory: homeDirectory).appendingPathComponent("\(tool.rawValue).json")
    }

    // The witness survives loss of the whole cache directory. Its presence
    // makes a missing header ambiguous even if no quarantine copy survives.
    public enum RecoveryWarning: Hashable, Sendable {
        case geminiCoverageLost
        case historyEvidenceLost
    }

    static func recoveryWarnings(homeDirectory: String) -> Set<RecoveryWarning> {
        var warnings: Set<RecoveryWarning> = []
        for tool in ToolType.allCases {
            warnings.formUnion(CostUsageScanCacheDatabase.recoveryWarnings(
                at: fileURL(homeDirectory: homeDirectory, tool: tool), tool: tool
            ))
        }
        return warnings
    }

    private static func cacheWitnessURL(_ database: URL) -> URL {
        database.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scan-cache-\(database.deletingPathExtension().lastPathComponent).seen")
    }

    private static func recordCacheWitness(_ url: URL) -> Bool {
        if FileManager.default.fileExists(atPath: url.path) { return true }
        do {
            try Data().write(to: url, options: .withoutOverwriting)
            return true
        } catch {
            return FileManager.default.fileExists(atPath: url.path)
        }
    }

    public static func load(
        homeDirectory: String, tool: ToolType, retentionDays: Int? = nil
    ) -> CostUsageScanCache {
        load(homeDirectory: homeDirectory, tool: tool, retentionDays: retentionDays, now: Date())
    }

    static func load(
        homeDirectory: String, tool: ToolType, retentionDays: Int?, now: Date
    ) -> CostUsageScanCache {
        var cache = CostUsageScanCache(retentionDays: retentionDays)
        cache.detachedEntries = nil
        let url = fileURL(homeDirectory: homeDirectory, tool: tool)
        let cutoff = CostUsageScanner.retentionCutoff(now: now, retentionDays: retentionDays)
        let witness = cacheWitnessURL(url)
        let cacheWasSeen = FileManager.default.fileExists(atPath: witness.path)
        guard let database = CostUsageScanCacheDatabase(url: url) else { return cache }
        cache.database = database
        let legacy = legacyFileURL(homeDirectory: homeDirectory, tool: tool)
        var header = database.readHeader()
        if tool == .gemini { cache.header.geminiCoverageLost = true }
        if database.invalidHeader || (header == nil && database.hasCommittedCheckpoint()) {
            guard database.recoverHeader(to: cache.header, quarantiningLegacy: legacy) else {
                cache.database = nil
                return cache
            }
            header = database.readHeader()
        }
        cache.recoveredDamage = database.recoveredDamage
        guard database.isUsable else {
            cache.database = nil
            return cache
        }
        if header == nil {
            // The quarantine may have completed immediately before a crash.
            if cacheWasSeen || database.recoveredDamage || !LastGoodStateFile(url: url, maxBytes: .max).quarantinedNames().isEmpty
                || !LastGoodStateFile(url: legacy, maxBytes: .max).quarantinedNames().isEmpty {
                cache.header.historyEvidenceLost = true
            }
            if tool == .gemini, cache.header.historyEvidenceLost != true {
                cache.header.geminiCoverageLost = nil
            }
            switch database.migrate(from: legacy, expected: cache.header, cutoff: cutoff) {
            case .absent:
                if cache.header.historyEvidenceLost == true { database.commit(cache.header) }
            case .committed(let migrated, let preservedDamage):
                header = migrated
                cache.recoveredDamage = cache.recoveredDamage || preservedDamage
            case .quarantined:
                if tool == .gemini { cache.header.geminiCoverageLost = true }
                cache.recoveredDamage = true
                cache.header.historyEvidenceLost = true
                database.commit(cache.header)
            case .deferred:
                // The source scan can proceed, but a checkpoint must not
                // create the header that would suppress the next import.
                cache.database = nil
            }
        }
        if var header {
            if header.schemaVersion > currentSchemaVersion {
                // A downgrade may scan its inputs, but must not rewrite the newer cache.
                cache.database = nil
                return cache
            }
            if tool == .gemini, header.geminiCoverageLost == true,
               let recovered = database.readGeminiCoverage() {
                header.coveredSessions = recovered
                header.geminiCoverageLost = nil
                database.commit(header)
            }
            if let imported = header.importedLegacy, imported.matches(legacy) {
                // A previous commit may have succeeded while removal failed.
                try? FileManager.default.removeItem(at: legacy)
            }
            if header.schemaVersion == currentSchemaVersion, header.retentionDays == cache.retentionDays {
                cache.header = header
            } else {
                cache.header.importedLegacy = header.importedLegacy
                cache.header.historyEvidenceLost = header.historyEvidenceLost
                cache.header.coveredSessions = header.coveredSessions
                cache.header.geminiCoverageLost = header.geminiCoverageLost
                database.reset(to: cache.header, cutoff: cutoff)
            }
        }
        if header != nil || cache.header.historyEvidenceLost == true {
            cache.recordedCacheWitness = recordCacheWitness(witness)
        }
        return cache
    }

    public func save(homeDirectory: String, tool: ToolType) {
        guard let detachedEntries else {
            database?.commit(header)
            return
        }
        let url = Self.fileURL(homeDirectory: homeDirectory, tool: tool)
        guard let database = CostUsageScanCacheDatabase(url: url) else { return }
        _ = Self.recordCacheWitness(Self.cacheWitnessURL(url))
        database.replace(with: detachedEntries, header: header)
    }

    public mutating func saveIfDirty(homeDirectory: String, tool: ToolType) {
        if database?.recoveredDamage == true, header.historyEvidenceLost != true {
            header.historyEvidenceLost = true
            dirty = true
        }
        guard dirty else { return }
        save(homeDirectory: homeDirectory, tool: tool)
        if let database, database.isUsable, !database.checkpointFailed {
            let url = Self.fileURL(homeDirectory: homeDirectory, tool: tool)
            recordedCacheWitness = Self.recordCacheWitness(Self.cacheWitnessURL(url))
        }
        dirty = false
    }

    /// Clear witnesses only when the accounting state that depended on the
    /// cache is also erased.
    @discardableResult
    public static func eraseAll(homeDirectory: String, includingWitnesses: Bool = false) -> Bool {
        let directory = cacheDirectory(homeDirectory: homeDirectory)
        guard VibeBarLocalStore.removeItemIfPresent(at: directory) else { return false }
        guard includingWitnesses else { return true }
        var removed = true
        for tool in ToolType.allCases {
            let database = fileURL(homeDirectory: homeDirectory, tool: tool)
            if !VibeBarLocalStore.removeItemIfPresent(at: cacheWitnessURL(database)) { removed = false }
        }
        return removed
    }
}
