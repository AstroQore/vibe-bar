import Foundation
import VibeBarLocalKit
import VibeBarLocalKit
import SQLite3

public enum UsageLedgerError: Error, Sendable {
    /// The SQLite file could not be opened or migrated.
    case open
    /// A statement failed to prepare, bind, or step.
    case statement
}

/// Durable per-request ledger for locally scanned CLI usage.
///
/// `CostUsageScanner` already parses every Codex / Claude / Gemini / Grok /
/// AntiGravity session log into per-request events, while the Cursor dashboard
/// fetcher supplies the same normalized event shape for account-wide usage.
/// The cost surface only keeps the *aggregate* (`CostSnapshot`); this actor
/// persists the events themselves so a usage UI can answer per-request questions —
/// "which model ran at 14:05?", "what did the last 200 requests cost?" —
/// without re-walking gigabytes of JSONL.
///
/// Shape mirrors `RemoteUsageLedger`: raw `sqlite3` C API, WAL, a 5 s busy
/// timeout, `CREATE TABLE IF NOT EXISTS` with a version stamp in a meta
/// table. Additive migrations preserve detail and daily rollups in place,
/// including rollups whose source logs are no longer available.
///
/// # Token column semantics
///
/// `CostUsageScanCache.ParsedEvent` carries `input` / `cache` /
/// `cacheCreation`, and those mean slightly different things per provider.
/// Ingest normalizes all of them into three non-overlapping columns:
///
/// | column           | source                                    |
/// |------------------|-------------------------------------------|
/// | `fresh_input`    | `event.input`                             |
/// | `cache_creation` | `max(0, event.cacheCreation ?? 0)`         |
/// | `cache_read`     | `max(0, event.cache - cache_creation)`    |
///
/// Per provider, verified against the scanner's construction sites:
///
/// - **Codex** — `input` is already `delta.input - delta.cached`, i.e.
///   non-cached prompt tokens; `cache` is `delta.cached` (cache *reads*);
///   `cacheCreation` is never set. → `cache_creation = 0`.
/// - **Claude** — `input` is `usage.input_tokens`, which Anthropic already
///   reports net of cache; `cache` is the **sum** of
///   `cache_read_input_tokens + cache_creation_input_tokens`, and
///   `cacheCreation` repeats the creation half. Subtracting recovers the
///   read half — exactly what the scanner's own costing does.
/// - **Gemini** — both the OTLP and chat-history parsers store
///   `max(0, rawInput - cached)` in `input` and `cached` in `cache`;
///   `cacheCreation` is never set.
/// - **Grok** — one row per model of each `turn_completed`: `input` is the
///   prompt minus cache reads and writes, `cache` is reads + writes and
///   `cacheCreation` the writes; the cost is Grok's own `costUsdTicks`
///   (`cost_source = 'reported'`) when the turn carries it.
/// - **AntiGravity** — the `.db` decoder stores the request's fresh prompt
///   (field 2) in `input`, its own cache read (field 5) in `cache`, and
///   leaves `cacheCreation` nil; the `.pb` RPC fallback has no cache data at
///   all and stores `0`.
/// - **Cursor** — dashboard rows report fresh input, cache writes, cache reads,
///   output, and authoritative metered cents independently. The fetcher keeps
///   those token columns non-overlapping and records them under `.grok`, so the
///   Workbench final total matches the combined SpaceXSI cost card.
///
/// So `cache_creation` is non-zero for Claude, Grok and Cursor when their
/// sources report writes, and the three columns sum to the real token count
/// without double counting anywhere.
///
/// # Source replacement
///
/// Every local harness except Claude has its rows replaced per source:
/// each row carries its source's stable identity in `source_key`, and after
/// a source's batch is written, the rows of that source the batch no longer
/// produced are deleted (`deleteSourceRowsMissing`). A parser correction
/// therefore replaces the rows it got wrong instead of adding to them. See
/// `sourceReplacedTools` for the members and their keys.
public actor UsageEventLedger: CostUsageEventSink {
    #if DEBUG
    private var failDashboard = false
    private var failEarliest = false
    #endif
    private var cloudGeneration: UInt64 = 0
    private var database: OpaquePointer?
    /// In-process change token for cheap view-model cache invalidation. It
    /// advances only after a batch mutation or erase commits successfully.
    private var contentRevisionValue: UInt64 = 0 {
        didSet { capacityUsageUpdates?.yield(()) }
    }
    private var syncRevision: UInt64 = 0 {
        didSet { capacityUsageUpdates?.yield(()) }
    }
    private var capacityIdentityRevision: UInt64 = 0
    private var capacityUsageUpdates: AsyncStream<Void>.Continuation?
    private var completedCapacityScans: Set<ToolType> = []
    private var incompleteCapacityScans: Set<ToolType> = []

    /// One subscriber, the capacity cache. Coalesce bursts of ingested files.
    public func capacityUsageChanges() -> AsyncStream<Void> {
        capacityUsageUpdates?.finish()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        capacityUsageUpdates = continuation
        continuation.yield(())
        return stream
    }

    public func quotaCapacityRevision() -> UInt64 {
        contentRevision() &+ capacityIdentityRevision
    }

    public func quotaCapacityReady(for tool: ToolType) throws -> Bool {
        guard completedCapacityScans.contains(tool) else { return false }
        return try !isRollupRebuildPending(tool)
    }
    public func quotaCapacityScanIsComplete(for tool: ToolType) -> Bool {
        !incompleteCapacityScans.contains(tool)
    }

    private var trackingSyncHours = false
    private var repricingForSync = false
    private var legacyPublication: (revision: Int64, retention: Int64, hours: [Int64: Int64],
                                    fallback: [CostHistoryStore.SyncDay], records: [SyncMutation])?
    private var syncAttachment: SyncUsageAttachment?
    private(set) var summaryEpoch: UInt64 = 0

    private var retiredURL: URL?
    private var detachAttempts = 0
    private var detachRetryAt: ContinuousClock.Instant?

    func retireSummary() throws {
        summaryEpoch &+= 1
        do { try attachSyncedUsage(nil) }
        catch {
            // A physical DETACH failure must not leave the logical
            // selection readable. Retry cleanup before any new attachment.
            if let previous = syncAttachment {
                previous.adopted?.selection?.cache.cancel()
                syncAttachment = nil
                retiredURL = previous.url
                detachAttempts = 0
                detachRetryAt = nil
                syncRevision &+= 1
            }
            throw error
        }
    }
    #if DEBUG
    private var failDetach = false
    func failNextSummaryDetach() { failDetach = true }
    #endif
    /// See `optimizeStorage`.
    private var didOptimizeStorage = false
    /// Picker inputs the Usage Stats page re-asks for on every reload. Both
    /// ignore the date range by design, so their only real input is the
    /// ledger's content — which is exactly what `contentRevisionValue`
    /// tracks. Keyed by the filter's tool/harness signature and dropped
    /// whole whenever the revision moves.
    private var pickerCacheRevision: UInt64?
    private var availableModelsCache: [String: [String]] = [:]
    private var earliestUsageCache: [String: Date?] = [:]
    private struct LocalTokenDay {
        let tool: String
        let day: String
        let tokens: Int64
    }
    private var syncTokenDaysCache: (revision: UInt64, days: [LocalTokenDay])?
    private var localTokenDaysCache: (revision: UInt64, days: [LocalTokenDay])?

    /// `tokenHeadlineTotals` groups the whole detail table by day and is
    /// called on every popover open and every cost refresh. Same reasoning:
    /// the answer can only move when the ledger does — plus the local day,
    /// because "today" and "peak" are relative to it.
    private var headlineCacheRevision: UInt64?
    private var headlineCacheDay: String?
    private var headlineCache: [String: UsageTokenHeadlineTotals] = [:]
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let calendar: Calendar
    private let dayFormatter: DateFormatter

    /// Number of local days kept as individual events before folding.
    public static let defaultDetailDays = 30

    /// v4 adds the nullable request-level `project` dimension in place.
    /// v5 adds the nullable request-timing columns `duration_ms` and
    /// `first_token_ms` (`UsageRequestTiming`), in place: see
    /// `migrateTimingColumns`.
    static let schemaVersion = 5
    private static let schemaVersionKey = "schema_version"
    private static let cursorToolMigrationKey = "cursor_tool_v1"
    /// Written by an earlier revision of the Cursor migration. Only read now,
    /// as a second "already ran" signal.
    private static let legacyCursorRollupMigrationKey = "cursor_rollup_tool_v1"
    static let harnessMigrationKey = "harness_v1"
    /// Undoes the first harness rule, which read `originator == "Codex Desktop"`
    /// as ChatGPT Work. See `migrateCodexDesktopHarnessRows`.
    static let codexHarnessFixupKey = "harness_v2"
    /// One-time re-ingest for the AntiGravity relative-clock recovery. See
    /// `migrateAntigravityRelativeClockReingest`.
    static let antigravityReclockKey = "antigravity_reclock_v1"
    static let codexCostingTierKey = "codex_costing_tier_v1"
    /// `cost_source` of a row whose cost the harness reported itself. Such a
    /// cost is a fact, not a price-table estimate: repricing leaves it alone.
    static let reportedCostSource = "reported"
    /// Marks a tool whose rollups the next complete scan rebuilds; see
    /// `finishRollupRebuildIfPending`.
    static let rollupRebuildPendingPrefix = "rollup_rebuild_pending:"
    private static let pricingRevisionKey = "pricing_revision"
    /// Row count at the last `ANALYZE`. See `refreshStatisticsIfStale`.
    private static let analyzeRowCountKey = "analyze_rows"
    private static let floorKeyPrefix = "detail_floor_day:"
    /// Guard rail on zero-filled trend enumeration: ~135 years of daily
    /// buckets. A filter wider than this is a caller bug, not a chart.
    private static let maximumTrendBuckets = 50_000

    public init(url: URL = VibeBarLocalStore.usageEventsLedgerURL, timeZone: TimeZone = .current) throws {
        if url == VibeBarLocalStore.usageEventsLedgerURL {
            try VibeBarLocalStore.ensureBaseDirectory()
        }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.locale = Locale(identifier: "en_US_POSIX")
        gregorian.timeZone = timeZone
        self.calendar = gregorian
        let formatter = DateFormatter()
        formatter.calendar = gregorian
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = gregorian.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        self.dayFormatter = formatter

        var handle: OpaquePointer?
        guard sqlite3_open_v2(
            url.path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK, let handle
        else {
            if handle != nil { sqlite3_close_v2(handle) }
            throw UsageLedgerError.open
        }
        sqlite3_busy_timeout(handle, 5_000)
        do {
            try Self.initialize(handle)
            try ViewerDay.install(on: handle, calendar: gregorian, formatter: formatter)
            database = handle
        } catch {
            sqlite3_close_v2(handle)
            throw error
        }
        Task { await self.optimizeStorage() }
    }

    deinit {
        if let database { sqlite3_close_v2(database) }
    }

    /// One-time storage upkeep the query planner needs and correctness does
    /// not: building the harness index on an established ledger, refreshing
    /// `sqlite_stat1`, and returning freed pages to the filesystem.
    ///
    /// Deliberately outside `initialize`. That runs synchronously inside
    /// `init`, which `AppEnvironment` calls on the main thread before the
    /// status item is installed — and on a 144k-row ledger this work measured
    /// ~750 ms the first time it ran. It happens on the actor's own executor
    /// instead, so a launch never waits on it. A query that somehow arrives
    /// first performs it inline rather than running unindexed.
    public func optimizeStorage() {
        guard !didOptimizeStorage, let database else { return }
        didOptimizeStorage = true
        _ = sqlite3_exec(database, Self.harnessIndexSQL, nil, nil, nil)
        _ = sqlite3_exec(database, Self.sourceIndexSQL, nil, nil, nil)
        // Superseded by the general source index above (branch builds only).
        _ = sqlite3_exec(database, "DROP INDEX IF EXISTS usage_events_codex_source_idx", nil, nil, nil)
        Self.refreshStatisticsIfStale(database)
        Self.reclaimFreePages(database)
    }

    /// Give freed pages back to the filesystem, in bounded steps.
    ///
    /// `rollupAndPrune` deletes the detail rows of every day older than 30,
    /// and retention deletes whole rollups; without `auto_vacuum` those pages
    /// stay in the file forever. New databases are created `INCREMENTAL` (see
    /// `initialize`), which makes this a short, bounded `incremental_vacuum`.
    ///
    /// An older database was created with `auto_vacuum=NONE`, and the only
    /// way to change that is a full `VACUUM` — which rewrites the whole file.
    /// So it happens here, on the actor's executor rather than at launch,
    /// once, and only when the freelist has grown large enough to be worth
    /// it. A healthy ledger never takes that branch.
    private static let vacuumConversionFreeByteThreshold = 32 * 1024 * 1024
    /// ~8 MiB per pass at a 4 KiB page size. Enough to keep up with a day of
    /// pruning without holding the actor for long.
    private static let incrementalVacuumPages = 2_000

    private static func reclaimFreePages(_ database: OpaquePointer) {
        let mode = scalarInt(database, "PRAGMA auto_vacuum") ?? 0
        if mode == 2 {
            _ = sqlite3_exec(
                database, "PRAGMA incremental_vacuum(\(incrementalVacuumPages))", nil, nil, nil
            )
            return
        }
        let pageSize = scalarInt(database, "PRAGMA page_size") ?? 4_096
        let freeBytes = (scalarInt(database, "PRAGMA freelist_count") ?? 0) * pageSize
        guard freeBytes >= vacuumConversionFreeByteThreshold else { return }
        guard sqlite3_exec(database, "PRAGMA auto_vacuum=INCREMENTAL", nil, nil, nil) == SQLITE_OK else {
            return
        }
        _ = sqlite3_exec(database, "VACUUM", nil, nil, nil)
    }

    // MARK: - Schema

    private static func initialize(_ database: OpaquePointer) throws {
        // `auto_vacuum` first, and before `journal_mode`: it is written into
        // the file header, and the header is fixed by the first statement
        // that touches the file — setting WAL ahead of it measurably leaves
        // the mode at NONE. On an established database this line is a no-op
        // and the conversion happens in `optimizeStorage` instead.
        let preamble = """
            PRAGMA auto_vacuum=INCREMENTAL;
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS ledger_meta (
                key TEXT PRIMARY KEY,
                value TEXT
            );
            """
        guard sqlite3_exec(database, preamble, nil, nil, nil) == SQLITE_OK else {
            throw UsageLedgerError.open
        }
        if let stored = storedSchemaVersion(database), stored != schemaVersion {
            if stored == 3 || stored == 4 {
                // Project attribution (v4) and request timing (v5) are
                // nullable detail-only dimensions. Preserve daily rollups:
                // their source logs may already have aged out, and dropping
                // them would erase all-time totals and historical token peaks
                // permanently.
                if stored == 3 {
                    guard migrateProjectColumn(database) else { throw UsageLedgerError.open }
                }
                guard migrateTimingColumns(database) else { throw UsageLedgerError.open }
            } else {
                // Unknown historical shapes remain reconstructible from the
                // on-disk scan cache; only those take the full reset path.
                let reset = """
                    DROP TABLE IF EXISTS cursor_cloud_ids;
                    DROP TABLE IF EXISTS grok_desktop_receipts;
                    DROP TABLE IF EXISTS grok_cli_turns;
                    DROP TABLE IF EXISTS grok_rebuild_turns;
                    DROP TABLE IF EXISTS usage_events;
                    DROP TABLE IF EXISTS usage_daily_rollups;
                    DROP TABLE IF EXISTS ingested_files;
                    DROP TABLE IF EXISTS antigravity_folded;
                    DROP TABLE IF EXISTS antigravity_legacy_files;
                    DROP TABLE IF EXISTS antigravity_legacy_days;
                    DROP TABLE IF EXISTS antigravity_replay;
                    DELETE FROM ledger_meta;
                    """
                guard sqlite3_exec(database, reset, nil, nil, nil) == SQLITE_OK else {
                    throw UsageLedgerError.open
                }
            }
        }
        let schema = """
            CREATE TABLE IF NOT EXISTS grok_cli_turns (
                source TEXT PRIMARY KEY, owner TEXT NOT NULL, day TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS grok_cli_owner ON grok_cli_turns(owner);
            CREATE TABLE IF NOT EXISTS grok_rebuild_turns (
                owner TEXT NOT NULL, source TEXT NOT NULL, day TEXT NOT NULL, PRIMARY KEY(owner, source)
            );
            CREATE INDEX IF NOT EXISTS grok_rebuild_day ON grok_rebuild_turns(day);
            CREATE TABLE IF NOT EXISTS grok_desktop_receipts (
                source TEXT PRIMARY KEY, ts INTEGER NOT NULL, day TEXT NOT NULL, replaced INTEGER DEFAULT 0, loop INTEGER DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS usage_events (
                id INTEGER PRIMARY KEY,
                tool TEXT NOT NULL,
                ts INTEGER NOT NULL,
                day TEXT NOT NULL,
                model TEXT NOT NULL,
                harness TEXT,
                project TEXT,
                fresh_input INTEGER NOT NULL DEFAULT 0,
                output INTEGER NOT NULL DEFAULT 0,
                cache_read INTEGER NOT NULL DEFAULT 0,
                cache_creation INTEGER NOT NULL DEFAULT 0,
                cost_micros INTEGER,
                session_id TEXT,
                message_id TEXT,
                request_id TEXT,
                service_tier TEXT,
                is_sidechain INTEGER,
                path_role TEXT,
                source_key TEXT,
                dedupe_key TEXT NOT NULL UNIQUE,
                duration_ms INTEGER,
                first_token_ms INTEGER,
                cost_source TEXT,
                cache_creation_1h INTEGER,
                status TEXT,
                native_identity TEXT,
                native_session_id TEXT,
                usage_parser_version INTEGER NOT NULL DEFAULT 1
            );
            CREATE INDEX IF NOT EXISTS usage_events_tool_ts_idx ON usage_events(tool, ts);
            CREATE INDEX IF NOT EXISTS usage_events_ts_id_idx ON usage_events(ts DESC, id DESC);
            CREATE INDEX IF NOT EXISTS usage_events_day_idx ON usage_events(day);
            CREATE INDEX IF NOT EXISTS usage_events_model_idx ON usage_events(model);
            CREATE INDEX IF NOT EXISTS usage_events_project_idx ON usage_events(project);
            CREATE TABLE IF NOT EXISTS usage_daily_rollups (
                day TEXT NOT NULL,
                tool TEXT NOT NULL,
                harness TEXT NOT NULL DEFAULT '',
                model TEXT NOT NULL,
                requests INTEGER NOT NULL DEFAULT 0,
                fresh_input INTEGER NOT NULL DEFAULT 0,
                output INTEGER NOT NULL DEFAULT 0,
                cache_read INTEGER NOT NULL DEFAULT 0,
                cache_creation INTEGER NOT NULL DEFAULT 0,
                cost_micros INTEGER NOT NULL DEFAULT 0,
                unpriced INTEGER NOT NULL DEFAULT 0,
                failed INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY(day, tool, harness, model)
            );
            CREATE TABLE IF NOT EXISTS cursor_cloud_ids (
                key TEXT PRIMARY KEY, day TEXT NOT NULL, source_key TEXT NOT NULL
            ) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS cursor_cloud_day ON cursor_cloud_ids(day);
            CREATE TABLE IF NOT EXISTS antigravity_folded (
                source_key TEXT NOT NULL, request_hash TEXT NOT NULL, day TEXT NOT NULL,
                PRIMARY KEY(source_key, request_hash)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS antigravity_replay (
                file_key TEXT PRIMARY KEY, day TEXT NOT NULL
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS antigravity_legacy_days (
                day TEXT PRIMARY KEY, requests INTEGER NOT NULL, input INTEGER NOT NULL,
                output INTEGER NOT NULL, cache_read INTEGER NOT NULL,
                winners TEXT NOT NULL DEFAULT '[]'
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS antigravity_legacy_files (
                file_key TEXT PRIMARY KEY, mtime REAL NOT NULL, size INTEGER NOT NULL, last_day TEXT NOT NULL
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS ingested_files (
                tool TEXT NOT NULL,
                file_key TEXT NOT NULL,
                mtime REAL NOT NULL,
                size INTEGER NOT NULL,
                usage_parser_version INTEGER NOT NULL DEFAULT 1,
                PRIMARY KEY(tool, file_key)
            );
            CREATE TABLE IF NOT EXISTS usage_rollup_rebuild (
                tool TEXT NOT NULL,
                source_key TEXT NOT NULL,
                day TEXT NOT NULL,
                harness TEXT NOT NULL DEFAULT '',
                model TEXT NOT NULL,
                requests INTEGER NOT NULL DEFAULT 0,
                fresh_input INTEGER NOT NULL DEFAULT 0,
                output INTEGER NOT NULL DEFAULT 0,
                cache_read INTEGER NOT NULL DEFAULT 0,
                cache_creation INTEGER NOT NULL DEFAULT 0,
                cost_micros INTEGER NOT NULL DEFAULT 0,
                unpriced INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY(tool, source_key, day, harness, model)
            );
            CREATE TABLE IF NOT EXISTS usage_source_rollups (
                tool TEXT NOT NULL,
                source_key TEXT NOT NULL,
                day TEXT NOT NULL,
                harness TEXT NOT NULL DEFAULT '',
                model TEXT NOT NULL,
                requests INTEGER NOT NULL DEFAULT 0,
                fresh_input INTEGER NOT NULL DEFAULT 0,
                output INTEGER NOT NULL DEFAULT 0,
                cache_read INTEGER NOT NULL DEFAULT 0,
                cache_creation INTEGER NOT NULL DEFAULT 0,
                cost_micros INTEGER NOT NULL DEFAULT 0,
                unpriced INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY(tool, source_key, day, harness, model)
            );
            CREATE TABLE IF NOT EXISTS usage_rollup_rebuild_days (
                tool TEXT NOT NULL,
                source_key TEXT NOT NULL,
                day TEXT NOT NULL,
                PRIMARY KEY(tool, source_key, day)
            );
            """
        guard sqlite3_exec(database, schema, nil, nil, nil) == SQLITE_OK else {
            throw UsageLedgerError.open
        }
        // Harness first: the Cursor migration below writes `usage_daily_rollups`
        // through its primary key, and that key only gains `harness` here.
        guard Self.migrateHarnessColumns(database) else {
            throw UsageLedgerError.open
        }
        guard Self.migrateCodexDesktopHarnessRows(database) else {
            throw UsageLedgerError.open
        }
        guard Self.migrateCursorToolRows(database) else {
            throw UsageLedgerError.open
        }
        // Earlier preview builds advanced the file floor on cloud imports.
        // Preserve a real file floor, including one backed only by rollups.
        if storedMetaValue(database, CursorCloud.floorKey) == nil,
           storedMetaValue(database, floorKeyPrefix + "cursor") != nil {
            // Displacement and retention remove IDs but leave the account
            // window until erase. Either proves the preview used cloud history.
            let preview = """
                (EXISTS(SELECT 1 FROM cursor_cloud_ids)
                 OR EXISTS(SELECT 1 FROM ledger_meta WHERE key GLOB 'cloud:*'))
                """
            let split = """
                BEGIN IMMEDIATE;
                INSERT OR IGNORE INTO ledger_meta(key,value)
                    SELECT '\(CursorCloud.floorKey)',value FROM ledger_meta
                    WHERE key='\(floorKeyPrefix)cursor' AND \(preview);
                DELETE FROM ledger_meta WHERE key='\(floorKeyPrefix)cursor'
                    AND \(preview)
                    AND NOT EXISTS(SELECT 1 FROM ingested_files WHERE tool='cursor')
                    AND NOT EXISTS(SELECT 1 FROM usage_events WHERE tool='cursor' \(excludeCloud))
                    AND NOT EXISTS(SELECT 1 FROM usage_daily_rollups WHERE tool='cursor' \(excludeCloud));
                COMMIT;
                """
            guard sqlite3_exec(database, split, nil, nil, nil) == SQLITE_OK else {
                sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
                throw UsageLedgerError.open
            }
        }
        // Capture before *any* older re-ingest removes source fingerprints.
        // The marker guards subsequent opens, including a restart before ingest.
        if storedMetaValue(database, antigravityStepDateReingestKey) == nil {
            let capture = """
                INSERT OR IGNORE INTO antigravity_legacy_days(day, requests, input, output, cache_read)
                SELECT day, SUM(requests), SUM(fresh_input), SUM(output), SUM(cache_read)
                FROM usage_daily_rollups WHERE tool = 'antigravity' GROUP BY day;
                INSERT OR IGNORE INTO antigravity_legacy_files
                SELECT file_key, mtime, size, (SELECT MAX(day) FROM usage_daily_rollups WHERE tool = 'antigravity')
                FROM ingested_files WHERE tool = 'antigravity' AND size > 0
                AND EXISTS (SELECT 1 FROM usage_daily_rollups WHERE tool = 'antigravity');
                """
            guard sqlite3_exec(database, capture, nil, nil, nil) == SQLITE_OK else { throw UsageLedgerError.open }
        }
        guard Self.migrateAntigravityRelativeClockReingest(database) else {
            throw UsageLedgerError.open
        }
        guard Self.migrateCodexCostingTierReingest(database) else {
            throw UsageLedgerError.open
        }
        // Column additions come after every table rebuild above: the harness
        // migration recreates `usage_daily_rollups` from a fixed column list,
        // so a column added before it would be dropped again on the same
        // open. `cost_source` is nullable and detail-only; adding it is a schema
        // edit SQLite does without touching a row, so it needs no version
        // bump and no re-ingest.
        guard let hasCostSource = hasColumn(database, table: "usage_events", column: "cost_source") else {
            throw UsageLedgerError.open
        }
        if !hasCostSource,
           sqlite3_exec(database, "ALTER TABLE usage_events ADD COLUMN cost_source TEXT", nil, nil, nil) != SQLITE_OK {
            throw UsageLedgerError.open
        }
        // Same for the one-hour cache-write split and the request status:
        // nullable, detail-only, filled as sources are re-read.
        for (table, column, type) in [
            ("usage_events", "cache_creation_1h", "INTEGER"),
            ("usage_events", "status", "TEXT"),
            ("usage_events", "native_identity", "TEXT"),
            ("usage_events", "native_session_id", "TEXT"),
            ("usage_events", "usage_parser_version", "INTEGER NOT NULL DEFAULT 1"),
            ("ingested_files", "usage_parser_version", "INTEGER NOT NULL DEFAULT 1"),
            // A day's failed requests outlive its detail rows here.
            ("usage_daily_rollups", "failed", "INTEGER NOT NULL DEFAULT 0"),
            // The one-hour part of a folded day's cache writes, so a
            // price revision that reprices the day keeps the split. Days
            // folded before it existed read 0: every write a 5-minute one.
            ("usage_daily_rollups", "cache_creation_1h", "INTEGER NOT NULL DEFAULT 0")
        ] {
            guard let has = hasColumn(database, table: table, column: column) else {
                throw UsageLedgerError.open
            }
            if !has,
               sqlite3_exec(database, "ALTER TABLE \(table) ADD COLUMN \(column) \(type)", nil, nil, nil) != SQLITE_OK {
                throw UsageLedgerError.open
            }
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            """
            INSERT INTO ledger_meta(key, value) VALUES(?, ?)
               ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """,
            -1, &statement, nil
        ) == SQLITE_OK, let statement else { throw UsageLedgerError.open }
        defer { sqlite3_finalize(statement) }
        let destructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, schemaVersionKey, -1, destructor)
        sqlite3_bind_text(statement, 2, String(schemaVersion), -1, destructor)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw UsageLedgerError.open }
    }

    /// SQL `CASE` that maps a `tool` column to its default harness, generated
    /// from `Harness.defaultHarness(for:)` so the mapping lives in exactly one
    /// place. Tools with no harness (the misc providers, which never reach
    /// this ledger) fall through to `''` — the rollup key's non-null sentinel.
    private static func defaultHarnessCaseSQL(column: String = "tool") -> String {
        let branches = ToolType.allCases.compactMap { tool -> String? in
            guard let harness = Harness.defaultHarness(for: tool) else { return nil }
            return "WHEN '\(tool.rawValue)' THEN '\(harness.rawValue)'"
        }
        return "CASE \(column) \(branches.joined(separator: " ")) ELSE '' END"
    }

    private static func hasColumn(_ database: OpaquePointer, table: String, column: String) -> Bool? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "PRAGMA table_info(\(table))", -1, &statement, nil
        ) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let raw = sqlite3_column_text(statement, 1) else { continue }
            if String(cString: raw) == column { return true }
        }
        return false
    }

    @discardableResult
    private static func migrateProjectColumn(_ database: OpaquePointer) -> Bool {
        guard let hasProject = hasColumn(database, table: "usage_events", column: "project") else {
            return false
        }
        guard sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            return false
        }
        func rollback() -> Bool {
            sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            return false
        }
        if !hasProject {
            guard sqlite3_exec(
                database,
                "ALTER TABLE usage_events ADD COLUMN project TEXT",
                nil, nil, nil
            ) == SQLITE_OK else { return rollback() }
        }
        let sql = """
            CREATE INDEX IF NOT EXISTS usage_events_project_idx ON usage_events(project);
            DELETE FROM ingested_files WHERE tool IN ('codex', 'claude');
            """
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK,
              sqlite3_exec(database, "COMMIT", nil, nil, nil) == SQLITE_OK
        else { return rollback() }
        return true
    }

    /// Add the request-timing columns to an existing ledger without
    /// discarding a single retained row.
    ///
    /// Both are nullable and detail-only — a daily rollup has no request to
    /// time. The timing comes from log lines a warm scan cache never kept, so
    /// existing rows can only be filled by re-reading the logs: dropping the
    /// Codex and Claude fingerprints (the two scanners that time requests)
    /// makes the next scan re-ingest every retained file, and the conflict
    /// clause in `insertEventSQL` writes the columns onto the rows already
    /// there. Other tools' rows have no timing to gain and keep theirs.
    @discardableResult
    static func migrateTimingColumns(_ database: OpaquePointer) -> Bool {
        guard let hasDuration = hasColumn(database, table: "usage_events", column: "duration_ms"),
              let hasFirstToken = hasColumn(database, table: "usage_events", column: "first_token_ms")
        else { return false }
        guard sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            return false
        }
        func rollback() -> Bool {
            sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            return false
        }
        var statements: [String] = []
        if !hasDuration { statements.append("ALTER TABLE usage_events ADD COLUMN duration_ms INTEGER") }
        if !hasFirstToken { statements.append("ALTER TABLE usage_events ADD COLUMN first_token_ms INTEGER") }
        statements.append(
            "DELETE FROM ingested_files WHERE tool IN ('\(ToolType.codex.rawValue)', '\(ToolType.claude.rawValue)')"
        )
        for sql in statements {
            guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { return rollback() }
        }
        guard sqlite3_exec(database, "COMMIT", nil, nil, nil) == SQLITE_OK else { return rollback() }
        return true
    }

    /// Add the `harness` dimension to an existing ledger without discarding a
    /// single retained row.
    ///
    /// `usage_events` only needs a nullable column plus a backfill.
    /// `usage_daily_rollups` needs its primary key widened to
    /// `(day, tool, harness, model)`, which SQLite cannot do with
    /// `ALTER TABLE`, so that one is rebuilt and copied across.
    ///
    /// Historical rows are backfilled with each tool's default harness. That
    /// is honest but not omniscient: ChatGPT Desktop rollouts already folded
    /// into `usage_daily_rollups` stay attributed to "Codex" forever, because
    /// their per-request evidence is gone. Detail rows *are* corrected — the
    /// migration drops Codex's ingest fingerprints so the next scan re-reads
    /// every rollout's `originator` and re-stamps them.
    @discardableResult
    static func migrateHarnessColumns(_ database: OpaquePointer) -> Bool {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var marker: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "SELECT 1 FROM ledger_meta WHERE key = ?", -1, &marker, nil
        ) == SQLITE_OK, let marker else { return false }
        sqlite3_bind_text(marker, 1, harnessMigrationKey, -1, transient)
        let alreadyMigrated = sqlite3_step(marker) == SQLITE_ROW
        sqlite3_finalize(marker)
        if alreadyMigrated { return true }

        guard let eventsHasHarness = hasColumn(database, table: "usage_events", column: "harness"),
              let rollupsHasHarness = hasColumn(
                database, table: "usage_daily_rollups", column: "harness"
              )
        else { return false }

        guard sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            return false
        }
        func rollback() -> Bool {
            sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            return false
        }

        if !eventsHasHarness {
            let sql = """
                ALTER TABLE usage_events ADD COLUMN harness TEXT;
                UPDATE usage_events
                   SET harness = \(defaultHarnessCaseSQL())
                 WHERE harness IS NULL;
                UPDATE usage_events SET harness = NULL WHERE harness = '';
                """
            guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { return rollback() }
        }

        if !rollupsHasHarness {
            let sql = """
                CREATE TABLE usage_daily_rollups_harness_v1 (
                    day TEXT NOT NULL,
                    tool TEXT NOT NULL,
                    harness TEXT NOT NULL DEFAULT '',
                    model TEXT NOT NULL,
                    requests INTEGER NOT NULL DEFAULT 0,
                    fresh_input INTEGER NOT NULL DEFAULT 0,
                    output INTEGER NOT NULL DEFAULT 0,
                    cache_read INTEGER NOT NULL DEFAULT 0,
                    cache_creation INTEGER NOT NULL DEFAULT 0,
                    cost_micros INTEGER NOT NULL DEFAULT 0,
                    unpriced INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY(day, tool, harness, model)
                );
                INSERT INTO usage_daily_rollups_harness_v1(
                       day, tool, harness, model, requests, fresh_input, output,
                       cache_read, cache_creation, cost_micros, unpriced
                   )
                   SELECT day, tool, \(defaultHarnessCaseSQL()), model, requests,
                          fresh_input, output, cache_read, cache_creation,
                          cost_micros, unpriced
                     FROM usage_daily_rollups;
                DROP TABLE usage_daily_rollups;
                ALTER TABLE usage_daily_rollups_harness_v1 RENAME TO usage_daily_rollups;
                """
            guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { return rollback() }
        }

        // Codex is the only tool whose harness cannot be inferred from the
        // tool alone, so its files have to be walked again. Dropping the
        // ingest fingerprints is what lets the next scan re-emit them; the
        // rows themselves survive and are updated in place on `dedupe_key`.
        if !eventsHasHarness {
            guard sqlite3_exec(
                database,
                "DELETE FROM ingested_files WHERE tool = '\(ToolType.codex.rawValue)'",
                nil, nil, nil
            ) == SQLITE_OK else { return rollback() }
        }

        var insertMarker: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "INSERT INTO ledger_meta(key, value) VALUES(?, '1') ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            -1, &insertMarker, nil
        ) == SQLITE_OK, let insertMarker else { return rollback() }
        sqlite3_bind_text(insertMarker, 1, harnessMigrationKey, -1, transient)
        let markerResult = sqlite3_step(insertMarker)
        sqlite3_finalize(insertMarker)
        guard markerResult == SQLITE_DONE,
              sqlite3_exec(database, "COMMIT", nil, nil, nil) == SQLITE_OK
        else { return rollback() }
        return true
    }

    /// The first harness rule read `originator == "Codex Desktop"` as ChatGPT
    /// Work. It is not: that is the Codex tab of the desktop app, and only
    /// `codex_work_desktop` is ChatGPT Work. Fold the mis-stamped rows back
    /// into Codex — detail rows in place, rollups summed into whatever Codex
    /// row already holds the same day and model — then drop Codex's ingest
    /// fingerprints so the next scan re-stamps every rollout under the
    /// corrected rule.
    @discardableResult
    static func migrateCodexDesktopHarnessRows(_ database: OpaquePointer) -> Bool {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var marker: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "SELECT 1 FROM ledger_meta WHERE key = ?", -1, &marker, nil
        ) == SQLITE_OK, let marker else { return false }
        sqlite3_bind_text(marker, 1, codexHarnessFixupKey, -1, transient)
        let alreadyMigrated = sqlite3_step(marker) == SQLITE_ROW
        sqlite3_finalize(marker)
        if alreadyMigrated { return true }

        guard sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            return false
        }
        func rollback() -> Bool {
            sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            return false
        }

        let codexTool = ToolType.codex.rawValue
        let codex = Harness.codex.rawValue
        let chatgptWork = Harness.chatgptWork.rawValue
        let sql = """
            UPDATE usage_events
               SET harness = '\(codex)'
             WHERE tool = '\(codexTool)' AND harness = '\(chatgptWork)';
            INSERT INTO usage_daily_rollups(
                   day, tool, harness, model, requests, fresh_input, output,
                   cache_read, cache_creation, cost_micros, unpriced
               )
               SELECT day, tool, '\(codex)', model, requests, fresh_input, output,
                      cache_read, cache_creation, cost_micros, unpriced
                 FROM usage_daily_rollups
                WHERE tool = '\(codexTool)' AND harness = '\(chatgptWork)'
               ON CONFLICT(day, tool, harness, model) DO UPDATE SET
                   requests = usage_daily_rollups.requests + excluded.requests,
                   fresh_input = usage_daily_rollups.fresh_input + excluded.fresh_input,
                   output = usage_daily_rollups.output + excluded.output,
                   cache_read = usage_daily_rollups.cache_read + excluded.cache_read,
                   cache_creation = usage_daily_rollups.cache_creation + excluded.cache_creation,
                   cost_micros = usage_daily_rollups.cost_micros + excluded.cost_micros,
                   unpriced = usage_daily_rollups.unpriced + excluded.unpriced;
            DELETE FROM usage_daily_rollups
             WHERE tool = '\(codexTool)' AND harness = '\(chatgptWork)';
            DELETE FROM ingested_files WHERE tool = '\(codexTool)';
            """
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { return rollback() }

        var insertMarker: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "INSERT INTO ledger_meta(key, value) VALUES(?, '1') ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            -1, &insertMarker, nil
        ) == SQLITE_OK, let insertMarker else { return rollback() }
        sqlite3_bind_text(insertMarker, 1, codexHarnessFixupKey, -1, transient)
        let markerResult = sqlite3_step(insertMarker)
        sqlite3_finalize(insertMarker)
        guard markerResult == SQLITE_DONE,
              sqlite3_exec(database, "COMMIT", nil, nil, nil) == SQLITE_OK
        else { return rollback() }
        return true
    }

    /// AntiGravity stores scanned while the reader only understood absolute
    /// wall clocks (agent-session-kit <= 0.6.1, agy >= ~1.1.18 stores) emitted
    /// *empty* batches, and `ingest` recorded their fingerprints anyway. The
    /// scanner's parser-version bump makes those databases re-parse — but a
    /// re-emitted batch with an unchanged fingerprint short-circuits at the
    /// top of `ingest`, so the recovered request rows would never reach this
    /// ledger. Drop AntiGravity's ingest fingerprints once; rows that do
    /// exist survive and update in place on `dedupe_key`.
    @discardableResult
    static func migrateAntigravityRelativeClockReingest(_ database: OpaquePointer) -> Bool {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var marker: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "SELECT 1 FROM ledger_meta WHERE key = ?", -1, &marker, nil
        ) == SQLITE_OK, let marker else { return false }
        sqlite3_bind_text(marker, 1, antigravityReclockKey, -1, transient)
        let alreadyMigrated = sqlite3_step(marker) == SQLITE_ROW
        sqlite3_finalize(marker)
        if alreadyMigrated { return true }

        guard sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            return false
        }
        func rollback() -> Bool {
            sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            return false
        }
        guard sqlite3_exec(
            database,
            "DELETE FROM ingested_files WHERE tool = '\(ToolType.antigravity.rawValue)'",
            nil, nil, nil
        ) == SQLITE_OK else { return rollback() }

        var insertMarker: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "INSERT INTO ledger_meta(key, value) VALUES(?, '1') ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            -1, &insertMarker, nil
        ) == SQLITE_OK, let insertMarker else { return rollback() }
        sqlite3_bind_text(insertMarker, 1, antigravityReclockKey, -1, transient)
        let markerResult = sqlite3_step(insertMarker)
        sqlite3_finalize(insertMarker)
        guard markerResult == SQLITE_DONE,
              sqlite3_exec(database, "COMMIT", nil, nil, nil) == SQLITE_OK
        else { return rollback() }
        return true
    }

    /// Re-read Codex costing tiers once without dropping any retained rows
    /// or rollups. The tier may be inferred from config for legacy logs;
    /// recording it lets subsequent price revisions keep that estimate.
    @discardableResult
    static func migrateCodexCostingTierReingest(_ database: OpaquePointer) -> Bool {
        var marker: OpaquePointer?
        guard sqlite3_prepare_v2(database,
                                "SELECT 1 FROM ledger_meta WHERE key = 'codex_costing_tier_v1'",
                                -1, &marker, nil) == SQLITE_OK, let marker else { return false }
        let alreadyMigrated = sqlite3_step(marker) == SQLITE_ROW
        sqlite3_finalize(marker)
        if alreadyMigrated { return true }
        let sql = """
        BEGIN IMMEDIATE;
        DELETE FROM ingested_files WHERE tool = 'codex';
        INSERT INTO ledger_meta(key, value) VALUES('codex_costing_tier_v1', '1');
        COMMIT;
        """
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            return false
        }
        return true
    }

    /// v3 originally stored Cursor dashboard detail under `.grok`. Relabel
    /// those request rows — the only ones the source key can identify — and
    /// carry the Grok detail floor forward so the first `.cursor` batch cannot
    /// backfill days that were already folded away.
    ///
    /// Cursor history already folded into daily rollups under grok stays under
    /// grok; new days accrue under cursor. There is no per-request evidence
    /// left in a rollup row, and guessing from model families would re-attribute
    /// genuine Grok Build usage, so the rule is deliberately one-directional —
    /// the same bargain `migrateHarnessColumns` already strikes.
    ///
    /// The dedupe key needs no rewrite: it has always been
    /// `PrivacyPreservingHash.fileComponent(prefix: "cursor-ledger-v1",
    /// rawValue: sourceKey)` for these rows and does not encode the tool.
    @discardableResult
    static func migrateCursorToolRows(_ database: OpaquePointer) -> Bool {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var marker: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "SELECT 1 FROM ledger_meta WHERE key IN (?, ?)",
            -1,
            &marker,
            nil
        ) == SQLITE_OK, let marker else { return false }
        sqlite3_bind_text(marker, 1, cursorToolMigrationKey, -1, transient)
        sqlite3_bind_text(marker, 2, legacyCursorRollupMigrationKey, -1, transient)
        let alreadyMigrated = sqlite3_step(marker) == SQLITE_ROW
        sqlite3_finalize(marker)
        if alreadyMigrated { return true }

        guard sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            return false
        }
        func rollback() -> Bool {
            sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            return false
        }

        // The floor copy is not cosmetic: ingest skips any day at or below the
        // per-tool floor, so without it the first `.cursor` batch would
        // re-insert detail rows for days already counted in the rollups.
        let sql = """
            UPDATE usage_events
               SET tool = '\(ToolType.cursor.rawValue)',
                   harness = '\(Harness.cursor.rawValue)'
             WHERE tool = '\(ToolType.grok.rawValue)'
               AND source_key LIKE 'cursor-event-v1-%';
            INSERT INTO ledger_meta(key, value)
                 SELECT '\(floorKeyPrefix)cursor', value
                   FROM ledger_meta
                  WHERE key = '\(floorKeyPrefix)grok'
                    AND EXISTS(
                        SELECT 1 FROM usage_events
                         WHERE source_key LIKE 'cursor-event-v1-%'
                    )
               ON CONFLICT(key) DO UPDATE SET
                   value = MAX(ledger_meta.value, excluded.value);
            """
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { return rollback() }

        var insertMarker: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "INSERT INTO ledger_meta(key, value) VALUES(?, '1') ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            -1,
            &insertMarker,
            nil
        ) == SQLITE_OK, let insertMarker else { return rollback() }
        sqlite3_bind_text(insertMarker, 1, cursorToolMigrationKey, -1, transient)
        let markerResult = sqlite3_step(insertMarker)
        sqlite3_finalize(insertMarker)
        guard markerResult == SQLITE_DONE,
              sqlite3_exec(database, "COMMIT", nil, nil, nil) == SQLITE_OK
        else { return rollback() }
        return true
    }

    /// The harness filter has no index of its own without this: filtering by
    /// one means walking `usage_events_ts_id_idx` and fetching every row in
    /// range to test it. Ordered like the request page so a narrow harness is
    /// a range scan, and covering for the matching `COUNT(*)`.
    private static let harnessIndexSQL = """
        CREATE INDEX IF NOT EXISTS usage_events_harness_ts_idx
            ON usage_events(harness, ts DESC, id DESC)
        """

    /// `deleteSourceRowsMissing` looks a source's rows up after every batch
    /// of a source-replaced tool, as `tool = ? AND source_key = ?`. Partial
    /// on `source_key IS NOT NULL` (which that equality implies, so SQLite
    /// uses it): rows without a source — the pre-replacement ones — cost it
    /// nothing. Built in `optimizeStorage` rather than in `initialize` for
    /// the same launch-time reason as the harness index; `ingest` makes sure
    /// it exists before the first lookup.
    private static let sourceIndexSQL = """
        CREATE INDEX IF NOT EXISTS usage_events_source_idx
            ON usage_events(tool, source_key) WHERE source_key IS NOT NULL
        """

    /// Rebuild `sqlite_stat1` when the table's magnitude has moved.
    ///
    /// Without statistics SQLite assumes an equality test on an indexed
    /// column is selective. `tool`, `model` and `harness` are not: a few
    /// dozen distinct values spread over a hundred thousand rows. So the
    /// planner chose `usage_events_tool_ts_idx` (or `..._model_idx`) for a
    /// filtered request page and then sorted the *entire* matched set
    /// through a temp B-tree, instead of walking `usage_events_ts_id_idx`,
    /// which is already in the page's order and stops after one page.
    /// Real statistics make it pick the ordered index — measured on a
    /// 144k-row ledger, a two-model filter went from 12.3 ms to 0.4 ms and
    /// a narrow harness filter from 30.2 ms to 0.7 ms.
    ///
    /// `ANALYZE` costs ~40 ms there, so it is not something to run on every
    /// open. The ratios it records are stable while the table stays the same
    /// order of magnitude, which is what the planner actually consumes.
    private static func refreshStatisticsIfStale(_ database: OpaquePointer) {
        let rows = scalarInt(database, "SELECT COUNT(*) FROM usage_events") ?? 0
        let previous = storedMetaValue(database, analyzeRowCountKey).flatMap(Int.init)
        guard let previous else {
            runAnalyze(database, rows: rows)
            return
        }
        // Doubled or halved: everything in between leaves the planner's
        // choices unchanged, and re-running ANALYZE would just be a tax on
        // every launch.
        guard rows > previous * 2 || rows * 2 < previous else { return }
        runAnalyze(database, rows: rows)
    }

    private static func runAnalyze(_ database: OpaquePointer, rows: Int) {
        guard sqlite3_exec(database, "ANALYZE", nil, nil, nil) == SQLITE_OK else { return }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            """
            INSERT INTO ledger_meta(key, value) VALUES(?, ?)
               ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """,
            -1, &statement, nil
        ) == SQLITE_OK, let statement else { return }
        defer { sqlite3_finalize(statement) }
        let destructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, analyzeRowCountKey, -1, destructor)
        sqlite3_bind_text(statement, 2, String(rows), -1, destructor)
        _ = sqlite3_step(statement)
    }

    private static func scalarInt(_ database: OpaquePointer, _ sql: String) -> Int? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement
        else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private static func storedMetaValue(_ database: OpaquePointer, _ key: String) -> String? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "SELECT value FROM ledger_meta WHERE key = ?", -1, &statement, nil
        ) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        let destructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, key, -1, destructor)
        guard sqlite3_step(statement) == SQLITE_ROW,
              let raw = sqlite3_column_text(statement, 0)
        else { return nil }
        return String(cString: raw)
    }

    private static func storedSchemaVersion(_ database: OpaquePointer) -> Int? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "SELECT value FROM ledger_meta WHERE key = '\(schemaVersionKey)'",
            -1, &statement, nil
        ) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let raw = sqlite3_column_text(statement, 0)
        else { return nil }
        return Int(String(cString: raw))
    }

    // MARK: - Ingest

    /// `CostUsageEventSink` conformance. Failures are swallowed on purpose:
    /// the ledger is a side channel of the cost scan, and a locked or
    /// corrupt database must never take the scan (or the popover) down with
    /// it. The next refresh retries the same batch.
    public func consume(_ batch: UsageEventFileBatch) async {
        do {
            try ingest(batch)
        } catch {
            // Remembered until the pass ends: a rebuild must not take a
            // pass whose batch never landed as complete.
            passIngestFailures.insert(batch.tool)
        }
    }

    /// Check before scanPassFinished consumes the flag. Date correction
    /// must not commit history while the ledger still holds the old day.
    func failedToIngestDuringPass(_ tool: ToolType) -> Bool {
        passIngestFailures.contains(tool)
    }

    /// `CostUsageEventSink` conformance: the scanner finished a pass over
    /// `tool`. A complete pass whose every batch was ingested finishes a
    /// pending rollup rebuild; see `finishRollupRebuildIfPending`.
    public func scanPassFinished(tool: ToolType, complete: Bool) async {
        scanPassFinished(tool: tool, complete: complete, allowsHistoryReplacement: true)
    }

    func scanPassFinished(tool: ToolType, complete: Bool, allowsHistoryReplacement: Bool) {
        let failed = passIngestFailures.remove(tool) != nil
        guard complete, !failed else {
            incompleteCapacityScans.insert(tool)
            return
        }
        do {
            if allowsHistoryReplacement { try finishRollupRebuildIfPending(tool) }
            let recovered = incompleteCapacityScans.remove(tool) != nil
            if completedCapacityScans.insert(tool).inserted || recovered { capacityUsageUpdates?.yield(()) }
        } catch {
            if completedCapacityScans.remove(tool) != nil { capacityUsageUpdates?.yield(()) }
        }
    }

    public func contentRevision() -> UInt64 {
        if syncAttachment?.adopted?.selection?.cache.consumePublication() == true { syncRevision &+= 1 }
        return contentRevisionValue &+ syncRevision
    }

    func localContentRevision() -> UInt64 { contentRevisionValue }

    func hasStoredPublicationInput() throws -> Bool {
        // A cold, empty ledger has no local facts missing from a peer.
        let statement = try prepare("""
            SELECT EXISTS(SELECT 1 FROM main.usage_events)
                OR EXISTS(SELECT 1 FROM main.usage_daily_rollups)
            """)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return true }
        return sqlite3_column_int(statement, 0) != 0
    }

    /// Install connection-local triggers only while device sync uses this
    /// ledger. They see the same committed changes and rollbacks as the
    /// source rows, including replacements, metadata enrichment and deletes.
    func syncHourRevisions() throws -> [Int64: Int64] {
        if !trackingSyncHours {
            try execute("""
                CREATE TEMP TABLE IF NOT EXISTS sync_hour_versions (hour INTEGER PRIMARY KEY, revision INTEGER NOT NULL);
                CREATE TEMP TABLE IF NOT EXISTS sync_legacy_revision (revision INTEGER NOT NULL);
                INSERT INTO sync_legacy_revision VALUES (0);
                CREATE TEMP TRIGGER sync_legacy_insert AFTER INSERT ON main.usage_daily_rollups
                BEGIN UPDATE sync_legacy_revision SET revision=revision+1; END;
                CREATE TEMP TRIGGER sync_legacy_update AFTER UPDATE ON main.usage_daily_rollups
                BEGIN UPDATE sync_legacy_revision SET revision=revision+1; END;
                CREATE TEMP TRIGGER sync_legacy_delete AFTER DELETE ON main.usage_daily_rollups
                BEGIN UPDATE sync_legacy_revision SET revision=revision+1; END;
                CREATE TEMP TRIGGER IF NOT EXISTS sync_hour_insert AFTER INSERT ON main.usage_events
                BEGIN
                    INSERT INTO sync_hour_versions VALUES (NEW.ts - NEW.ts % 3600, 1)
                    ON CONFLICT(hour) DO UPDATE SET revision=revision+1;
                END;
                CREATE TEMP TRIGGER IF NOT EXISTS sync_hour_delete AFTER DELETE ON main.usage_events
                BEGIN
                    INSERT INTO sync_hour_versions VALUES (OLD.ts - OLD.ts % 3600, 1)
                    ON CONFLICT(hour) DO UPDATE SET revision=revision+1;
                END;
                CREATE TEMP TRIGGER IF NOT EXISTS sync_hour_update AFTER UPDATE ON main.usage_events
                WHEN OLD.ts IS NOT NEW.ts OR OLD.tool IS NOT NEW.tool OR OLD.harness IS NOT NEW.harness
                  OR OLD.model IS NOT NEW.model OR OLD.project IS NOT NEW.project OR OLD.session_id IS NOT NEW.session_id
                  OR OLD.native_session_id IS NOT NEW.native_session_id OR OLD.native_identity IS NOT NEW.native_identity
                  OR OLD.usage_parser_version IS NOT NEW.usage_parser_version OR OLD.fresh_input IS NOT NEW.fresh_input
                  OR OLD.output IS NOT NEW.output OR OLD.cache_read IS NOT NEW.cache_read
                  OR OLD.cache_creation IS NOT NEW.cache_creation OR OLD.cache_creation_1h IS NOT NEW.cache_creation_1h
                  OR OLD.service_tier IS NOT NEW.service_tier OR OLD.status IS NOT NEW.status
                  OR OLD.cost_source IS NOT NEW.cost_source OR OLD.cost_micros IS NOT NEW.cost_micros
                  OR OLD.day IS NOT NEW.day
                BEGIN
                    INSERT INTO sync_hour_versions VALUES (OLD.ts - OLD.ts % 3600, 1)
                    ON CONFLICT(hour) DO UPDATE SET revision=revision+1;
                    INSERT INTO sync_hour_versions
                    SELECT NEW.ts - NEW.ts % 3600, 1 WHERE OLD.ts / 3600 <> NEW.ts / 3600
                    ON CONFLICT(hour) DO UPDATE SET revision=revision+1;
                END;
                """)
            trackingSyncHours = true
        }
        var revisions: [Int64: Int64] = [:]
        try forEachDashboardRow("SELECT hour,revision FROM temp.sync_hour_versions", []) { statement in
            revisions[sqlite3_column_int64(statement, 0)] = sqlite3_column_int64(statement, 1)
        }
        return revisions
    }

    func stopTrackingSyncHours() throws {
        guard trackingSyncHours else { return }
        try execute("""
            DROP TRIGGER IF EXISTS temp.sync_hour_insert;
            DROP TRIGGER IF EXISTS temp.sync_hour_delete;
            DROP TRIGGER IF EXISTS temp.sync_hour_update;
            DROP TABLE IF EXISTS temp.sync_hour_versions;
            DROP TRIGGER IF EXISTS temp.sync_legacy_insert;
            DROP TRIGGER IF EXISTS temp.sync_legacy_update;
            DROP TRIGGER IF EXISTS temp.sync_legacy_delete;
            DROP TABLE IF EXISTS temp.sync_legacy_revision;
            """)
        trackingSyncHours = false
        legacyPublication = nil
    }

    @discardableResult
    func attachSyncedUsage(_ attachment: SyncUsageAttachment?, indexChanged: Bool = false,
                           expectedSummaryEpoch: UInt64? = nil) throws -> Bool {
        // This check and the attachment write share the ledger actor.
        if let expectedSummaryEpoch, expectedSummaryEpoch != summaryEpoch { return false }
        #if DEBUG
        if attachment == nil && failDetach { failDetach = false; throw UsageAuthoritySnapshotError.closed }
        #endif
        // A failed logical retirement can reuse the still-attached file.
        // Never expose the retired selection while retrying physical cleanup.
        let reuse = retiredURL != nil && retiredURL == attachment?.url
        if retiredURL != nil && !reuse {
            if attachment != nil, let detachRetryAt, .now < detachRetryAt { throw UsageAuthoritySnapshotError.closed }
            do { try execute("DETACH DATABASE device_usage") }
            catch {
                detachAttempts = min(9, detachAttempts + 1)
                detachRetryAt = .now + .seconds(1 << detachAttempts)
                throw error
            }
            detachRetryAt = nil
            retiredURL = nil
        }
        if attachment != syncAttachment {
            if attachment?.adopted?.selection?.cache.continues(syncAttachment?.adopted?.selection?.cache) != true {
                syncAttachment?.adopted?.selection?.cache.cancel()
            }
            if reuse { retiredURL = nil }
            else if attachment?.url != syncAttachment?.url {
                if syncAttachment != nil {
                    try execute("DETACH DATABASE device_usage")
                    syncAttachment = nil
                }
                if let attachment {
                    try run("ATTACH DATABASE ? AS device_usage", [.text(attachment.url.path)])
                }
            }
            syncAttachment = attachment
            syncRevision &+= 1
        } else if indexChanged {
            syncRevision &+= 1
        }
        return true
    }

    /// Screenshots of several devices: a demo home may ship the projection a
    /// real group would have produced. Never reached outside demo mode.
    public func attachDemoDevices(local: String, peers: Set<String>) throws {
        let url = URL(fileURLWithPath: RealHomeDirectory.path).appendingPathComponent(".vibebar/sync/sync.sqlite3")
        guard DemoMode.isEnabled, FileManager.default.fileExists(atPath: url.path) else { return }
        try attachDemoDevices(at: url, local: local, peers: peers)
    }

    func attachDemoDevices(at url: URL, local: String, peers: Set<String>) throws {
        try attachSyncedUsage(SyncUsageAttachment(url: url, localDevice: local, devices: peers))
        // Older screenshot databases predate the per-writer lower bound.
        do {
            try execute(SyncStore.writerBoundsSchema(attached: true))
        } catch {
            try? attachSyncedUsage(nil)
            throw error
        }
    }

    func usageCalendar() -> Calendar { calendar }

    func publishedUsageRevision() -> UInt64 {
        syncAttachment?.published == true ? syncRevision : contentRevision()
    }

    func publishedUsageScope() -> SyncUsageAttachment? {
        syncAttachment?.published == true ? syncAttachment : nil
    }

    public func usageDeviceIDs(_ selection: UsageDeviceSelection = .all) -> [String] {
        (includesLocal(selection) ? [syncAttachment?.localDevice ?? UsageDeviceSelection.localIdentifier] : [])
            + selectedPeers(selection)
    }

    private func includesLocal(_ selection: UsageDeviceSelection) -> Bool {
        if selection.usesLocalLedger { return true }
        if syncAttachment?.published == true { return false }
        guard case let .devices(ids) = selection else { return true }
        return ids.contains(UsageDeviceSelection.localIdentifier) ||
            syncAttachment.map { ids.contains($0.localDevice) } == true
    }

    private func selectedPeers(_ selection: UsageDeviceSelection) -> [String] {
        guard let syncAttachment, !selection.usesLocalLedger else { return [] }
        var devices = syncAttachment.devices
        if syncAttachment.published { devices.insert(syncAttachment.localDevice) }
        switch selection {
        case .all: return devices.subtracting(syncAttachment.excludedDevices).sorted()
        case .local: return []
        case var .devices(ids):
            if ids.contains(UsageDeviceSelection.localIdentifier) { ids.insert(syncAttachment.localDevice) }
            return devices.intersection(ids).sorted()
        }
    }

    private func rollupTable(_ selection: UsageDeviceSelection) -> String {
        let local = includesLocal(selection)
        guard let syncAttachment, syncAttachment.published else {
            return local ? "usage_daily_rollups" : "(SELECT * FROM usage_daily_rollups WHERE 0)"
        }
        if local { return "usage_daily_rollups" }
        if !syncAttachment.useLegacyTotals || syncAttachment.authoritative { return "(SELECT * FROM usage_daily_rollups WHERE 0)" }
        let devices = Set(selectedPeers(selection)).subtracting(syncAttachment.excludedLegacyDevices)
        let ids = devices.sorted().map { "'\($0)'" }.joined(separator: ",")
        return "(SELECT * FROM device_usage.usage_legacy_residual_v2 WHERE device IN (\(ids)))"
    }

    private func authorityTable(_ selection: UsageDeviceSelection) -> String? {
        guard let scope = syncAttachment, scope.authoritative, !selection.usesLocalLedger else { return nil }
        return SyncCostAuthority.table(Set(selectedPeers(selection)), excludingEarly: scope.excludedLegacyDevices)
    }

    private struct AuthorityDay {
        let tool: ToolType
        let day: String
        let tokens: Int64
        let micros: Int64
        let models: [SyncCostAuthority.ModelDay]
    }

    /// Whether a query answers from the group's published result instead of
    /// this Mac's own ledger.
    package func forceSelectionRefresh() { syncAttachment?.adopted?.selection?.cache.force() }

    func selectionUpdating(_ devices: UsageDeviceSelection) -> Bool {
        guard let scope = syncAttachment else { return false }
        return scope.adopted?.updating(devices, local: scope.localDevice) == true
    }

    package func appliedUsageBasis() -> SharedUsageState.Basis {
        syncAttachment?.adopted?.localProjection == false ? .shared : .local
    }

    package func readsAdoptedUsage(_ devices: UsageDeviceSelection) -> Bool {
        syncAttachment?.adopted != nil && !devices.usesLocalLedger
    }

    // Pin the selected rows before opening statements. Reject an attachment swap.
    private func prepareSelection(_ devices: UsageDeviceSelection) async throws -> AdoptedUsage? {
        guard case .devices(let ids) = devices, ids.count > 1,
              let scope = syncAttachment, scope.adopted != nil else { return nil }
        for delay in [0, 25, 75, 150] {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            guard let latest = syncAttachment, latest.url == scope.url, latest.localDevice == scope.localDevice,
                  let current = latest.adopted else { throw UsageAuthoritySnapshotError.changing }
            let revision = syncRevision
            do {
                let prepared = try await current.preparing(devices, local: latest.localDevice)
                try Task.checkCancellation()
                if revision == syncRevision { return prepared }
            } catch UsageAuthoritySnapshotError.changing { continue }
            catch UsageAuthoritySnapshotError.indexBehind { continue }
        }
        throw UsageAuthoritySnapshotError.changing
    }

    private func authorityDays(_ filter: UsageQueryFilter, _ preparedAdoption: AdoptedUsage?) throws -> [AuthorityDay]? {
        if let scope = syncAttachment, let adopted = scope.adopted, !filter.devices.usesLocalLedger {
            guard filter.range.duration > 0 else { return [] }
            let first = dayString(for: filter.range.start)
            let last = dayString(for: filter.range.end.addingTimeInterval(-0.000_001))
            let tools = Self.floorCheckTools(tools: filter.tools, harnesses: filter.harnesses)
            let models = filter.models.map(Set.init)
            guard first <= last else { return [] }
            return try (preparedAdoption ?? adopted).rows(filter.devices, local: scope.localDevice, range: first...last, tools: tools).compactMap { row in
                guard row.day >= first, row.day <= last, tools?.contains(row.tool) != false else { return nil }
                let attributed = row.models.filter { models?.contains($0.name) != false }.map {
                    SyncCostAuthority.ModelDay(name: $0.name, tokens: $0.tokens, micros: $0.micros)
                }
                let tokens = models == nil ? (row.ledgerTokens ?? row.tokens) : attributed.reduce(0) { $0 + $1.tokens }
                let micros = models == nil ? row.micros : attributed.reduce(0) { $0 + $1.micros }
                return AuthorityDay(tool: row.tool, day: row.day, tokens: tokens, micros: micros, models: attributed)
            }
        }
        guard let table = authorityTable(filter.devices) else { return nil }
        guard filter.range.duration > 0 else { return [] }
        let first = dayString(for: filter.range.start)
        let last = dayString(for: filter.range.end.addingTimeInterval(-0.000_001))
        let tools = filter.tools.map(Set.init)
        let harnessTools = filter.harnesses.map { Set($0.map(\.ledgerTool)) }
        let models = filter.models.map(Set.init)
        var result: [AuthorityDay] = []
        try forEachDashboardRow(
            "SELECT tool,day,tokens,micros,CAST(models AS TEXT),model_losses FROM \(table) WHERE day BETWEEN ? AND ?",
            [.text(first), .text(last)]
        ) { row in
            guard let tool = columnText(row, 0).flatMap(ToolType.init(rawValue:)), let day = columnText(row, 1),
                  tools?.contains(tool) != false, harnessTools?.contains(tool) != false else { return }
            let totalTokens = sqlite3_column_int64(row, 2)
            let totalMicros = sqlite3_column_int64(row, 3)
            let attributed = SyncCostAuthority.adjustedModels(
                columnText(row, 4).map { Data($0.utf8) }, losses: columnText(row, 5),
                tokens: totalTokens, micros: totalMicros
            ).filter { models?.contains($0.name) != false }
            let sumTokens = models == nil ? totalTokens : attributed.reduce(0) { $0 + $1.tokens }
            let sumMicros = models == nil ? totalMicros : attributed.reduce(0) { $0 + $1.micros }
            result.append(.init(tool: tool, day: day, tokens: sumTokens, micros: sumMicros, models: attributed))
        }
        guard models == nil, let tokenDays = try publishedLedgerTokenDays(filter, first: first, last: last)
        else { return result }
        var remaining = tokenDays
        result = result.map { day in
            let key = TokenDayKey(tool: day.tool, day: day.day)
            return AuthorityDay(tool: day.tool, day: day.day, tokens: remaining.removeValue(forKey: key) ?? 0,
                                micros: day.micros, models: day.models)
        }
        result += remaining.map { AuthorityDay(tool: $0.key.tool, day: $0.key.day, tokens: $0.value, micros: 0, models: []) }
        return result
    }

    private struct TokenDayKey: Hashable {
        let tool: ToolType
        let day: String
    }

    private func publishedLedgerTokenDays(_ filter: UsageQueryFilter, first: String, last: String)
        throws -> [TokenDayKey: Int64]? {
        guard let scope = syncAttachment else { return nil }
        var owners: Set<String> = []
        try forEachDashboardRow("SELECT device FROM device_usage.usage_cost_coverage", []) { row in
            if let device = columnText(row, 0) { owners.insert(device) }
        }
        let selected = Set(selectedPeers(filter.devices)).intersection(owners)
        var ready: Set<String> = []
        try forEachDashboardRow("SELECT device FROM device_usage.usage_token_coverage", []) { row in
            if let device = columnText(row, 0) { ready.insert(device) }
        }
        guard !selected.isEmpty, selected.isSubset(of: ready) else { return nil }
        let tools = filter.tools.map(Set.init)
        let harnessTools = filter.harnesses.map { Set($0.map(\.ledgerTool)) }
        let source = SyncTokenAuthority.table(selected, excludingEarly: scope.excludedLegacyDevices)
        var days: [TokenDayKey: Int64] = [:]
        try forEachDashboardRow("SELECT tool,day,SUM(tokens) FROM \(source) WHERE day BETWEEN ? AND ? GROUP BY tool,day",
                                [.text(first), .text(last)]) { row in
            guard let tool = columnText(row, 0).flatMap(ToolType.init(rawValue:)), let day = columnText(row, 1),
                  tools?.contains(tool) != false, harnessTools?.contains(tool) != false else { return }
            days[TokenDayKey(tool: tool, day: day)] = sqlite3_column_int64(row, 2)
        }
        return days
    }

    // When disabled this returns the literal table name used by the existing
    // queries. The remote index has one materialized winner per portable ID.
    private func detailTable(_ selection: UsageDeviceSelection) -> String {
        let hasLocal = includesLocal(selection)
        let peers = selectedPeers(selection)
        guard !peers.isEmpty else {
            return hasLocal ? "usage_events" : "(SELECT * FROM usage_events WHERE 0)"
        }
        let columns = """
            tool,ts,day,harness,model,project,fresh_input,output,cache_read,cache_creation,
            cost_micros,service_tier,session_id,status
            """
        // Device IDs in this set come from a verified roster (canonical UUIDs).
        let peerList = peers.map { "'\($0)'" }.joined(separator: ",")
        let remote = """
            SELECT -id AS id,\(columns.replacingOccurrences(of: "ts,day", with: "ts,viewer_day(ts) AS day")),
                   NULL AS source_key,NULL AS duration_ms,NULL AS first_token_ms,
                   device AS sync_device,project AS sync_project
              FROM device_usage.usage_remote_events WHERE winner=1 AND device IN (\(peerList))
            """
        guard hasLocal else { return "(\(remote))" }
        let local = syncAttachment!.localDevice
        return """
            (SELECT id,\(columns),source_key,duration_ms,first_token_ms,'\(local)' AS sync_device,NULL AS sync_project
               FROM main.usage_events UNION ALL \(remote))
            """
    }

    /// Tools whose rows are replaced per source, and what their source is.
    /// A row's `source_key` is `event.sourceKey` when the scanner set one,
    /// else the batch's `sourceKey`, else the file's own key:
    ///
    /// - Codex — the rollout's canonical path (`.jsonl` and its `.zst`).
    /// - Grok Build — the session (`CostUsageScanner.grokSourceKey`).
    /// - Mistral Vibe — the session directory (`mistralVibeSourceKey`).
    /// - Devin — each session in the one database (`devinSourceKey`).
    /// - The harnesses without a quota (`.noQuotaHarness`) — each session
    ///   (`noQuotaHarnessSourceKey`); a Mistral Vibe unified-store session is
    ///   its own source too (`mistralVibeUnifiedSourceKey`).
    /// - AntiGravity, Muse Code, Gemini CLI — the file: each `.db` / `.pb`
    ///   conversation, each `session.jsonl`, the telemetry log and each chat
    ///   file are sources of their own.
    ///
    /// Claude is not one of them: its rows are keyed by (session, message,
    /// request), which already upserts a re-read request in place, and a
    /// request copied into a subagent transcript is the same row as the
    /// parent's. Cursor is not either: its batch is a window of an account
    /// ledger, not a whole source, and each of its events carries its own
    /// identity (`cursor-event-v1`), revised in place.
    static let sourceReplacedTools: Set<ToolType> = [
        .codex, .grok, .mistralVibe, .devin, .antigravity, .muse, .gemini, .noQuotaHarness
    ]

    // Upgrade before either folding details away or comparing a desktop stop.
    // A rotated CLI file may never be readable again. Only successful, committed
    // session rows qualify, never another desktop receipt or a rollup estimate.
    private func backfillGrokCLI() throws {
        guard try scalarText("SELECT value FROM ledger_meta WHERE key='grok_cli_backfill'", []) == nil else { return }
        try execute("BEGIN IMMEDIATE")
        defer { if sqlite3_get_autocommit(database) == 0 { try? execute("ROLLBACK") } }
        let rows = try prepare("""
            SELECT session_id, message_id, source_key, day FROM usage_events
            WHERE tool=? AND source_key GLOB 'grok-session-v1-*'
              AND session_id <> '' AND message_id <> '' AND \(Self.succeededOrUnknownSQL)
            """)
        defer { sqlite3_finalize(rows) }
        bindAll([.text(ToolType.grok.rawValue)], to: rows)
        while true {
            let step = sqlite3_step(rows)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let session = columnText(rows, 0), let id = columnText(rows, 1),
                  let owner = columnText(rows, 2), let day = columnText(rows, 3) else { throw UsageLedgerError.statement }
            try run("INSERT OR IGNORE INTO grok_cli_turns(source, owner, day) VALUES(?,?,?)",
                    [.text(GrokDesktopTurn.source(session, id)), .text(owner), .text(day)])
        }
        try execute("INSERT OR REPLACE INTO ledger_meta(key,value) VALUES('grok_cli_backfill','1')")
        try execute("COMMIT")
    }

    // The queue is disposable only after this actor has committed it. Keep
    // first-seen dates through folding and remember positive CLI replacements.
    func reconcileGrokDesktop(
        _ rows: [PricedUsageEvent], home: String, epoch: GrokDesktopHook.Epoch, now: Date, cutoff: Date?, version: Int,
        summarize: Bool = true, loops: [String: Int] = [:]
    ) throws -> (CostUsageScanner.CostAggregator, [Date: DailyCostPoint])? {
        guard !passIngestFailures.contains(.grok), !Task.isCancelled else { throw UsageLedgerError.statement }
        try backfillGrokCLI()
        // Only committed winners qualify, including a session currently
        // unreadable or already folded. Parsed candidates are not evidence.
        var remove = try dayColumn("""
            SELECT r.source FROM grok_desktop_receipts r
            JOIN grok_cli_turns c ON c.source=r.source WHERE r.replaced=0
            """, [])
        var incoming: [PricedUsageEvent] = []
        for row in rows {
            guard let key = row.event.sourceKey else { continue }
            if try scalarText("SELECT source FROM grok_desktop_receipts WHERE source=? AND (replaced=1 OR loop>?)",
                              [.text(key), .integer(Int64(loops[key] ?? 0))]) != nil { continue }
            if try scalarText("SELECT source FROM grok_cli_turns WHERE source=?", [.text(key)]) != nil {
                remove.insert(key)
            }
            incoming.append(row)
        }
        if !incoming.isEmpty || !remove.isEmpty {
            let log = VibeBarLocalStore.baseDirectory(homeDirectory: home).appendingPathComponent(GrokDesktopHook.file)
            var batch = UsageEventFileBatch(tool: .grok, filePath: log.path, mtime: now, size: 0,
                events: incoming, retainedSince: cutoff, usageParserVersion: version)
            batch.supersededSources = remove
            batch.desktopQueue = true
            batch.desktopConsent = (home, epoch)
            batch.desktopLoops = loops
            try ingest(batch)
        }
        guard summarize else { return nil }
        let labels = try dayColumn("SELECT DISTINCT day FROM grok_desktop_receipts", [])
        let days = Set(labels.compactMap(dayFormatter.date(from:)))
        guard !days.isEmpty else { return nil }
        var totals = CostUsageScanner.CostAggregator(tool: .grok, now: now)
        let query = try prepare("""
            SELECT ts, NULL, model, fresh_input + output + cache_read + cache_creation, cost_micros, 1
              FROM usage_events WHERE tool = ? AND ts >= ? AND \(Self.succeededOrUnknownSQL)
            UNION ALL
            SELECT NULL, day, model, fresh_input + output + cache_read + cache_creation, cost_micros, requests
              FROM usage_daily_rollups WHERE tool = ? AND day >= ?
            """)
        defer { sqlite3_finalize(query) }
        bindAll([.text(ToolType.grok.rawValue), .integer(Int64((cutoff ?? .distantPast).timeIntervalSince1970)),
                 .text(ToolType.grok.rawValue), .text(cutoff.map(dayString(for:)) ?? "")], to: query)
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let model = columnText(query, 2) else { throw UsageLedgerError.statement }
            let day = columnText(query, 1).flatMap(dayFormatter.date(from:))
            totals.add(at: day ?? Date(timeIntervalSince1970: sqlite3_column_double(query, 0)), model: model,
                       input: Int(sqlite3_column_int64(query, 3)), output: 0, cache: 0,
                       costUSD: sqlite3_column_double(query, 4) / 1e6,
                       requests: Int(sqlite3_column_int64(query, 5)), dailyOnly: day != nil)
        }
        // Keep a zero share for days whose last desktop turn moved to CLI.
        var shares = Dictionary(uniqueKeysWithValues: days.map {
            ($0, DailyCostPoint(date: $0, costUSD: 0, totalTokens: 0))
        })
        let desktop = try prepare("""
            SELECT day, SUM(tokens), SUM(cost_micros) FROM (
                SELECT day, fresh_input + output + cache_read + cache_creation AS tokens, cost_micros
                FROM usage_events WHERE tool=? AND source_key GLOB 'grok-desktop-v1-*'
                  AND \(Self.succeededOrUnknownSQL)
                UNION ALL
                SELECT day, fresh_input + output + cache_read + cache_creation, cost_micros
                FROM usage_source_rollups WHERE tool=? AND source_key GLOB 'grok-desktop-v1-*'
            ) GROUP BY day
            """)
        defer { sqlite3_finalize(desktop) }
        bindAll([.text(ToolType.grok.rawValue), .text(ToolType.grok.rawValue)], to: desktop)
        while true {
            let step = sqlite3_step(desktop)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let key = columnText(desktop, 0), let day = dayFormatter.date(from: key)
            else { throw UsageLedgerError.statement }
            shares[day] = DailyCostPoint(date: day, costUSD: sqlite3_column_double(desktop, 2) / 1e6,
                                         totalTokens: Int(sqlite3_column_int64(desktop, 1)))
        }
        return (totals, shares)
    }

    /// Throwing form of `consume`, for tests and for callers that want to
    /// see ingest failures.
    public func ingest(_ batch: UsageEventFileBatch) throws {
        // Key on the rollout's canonical path: when Codex compresses
        // `rollout-X.jsonl` into `rollout-X.jsonl.zst` the events inside are
        // the same, and the `f:` dedupe keys below are seeded with this key,
        // so the renamed file must upsert the rows it already produced
        // rather than insert a second copy of every request.
        let fileKey = CostUsageScanCache.entryKey(for: CodexRolloutFile.canonicalPath(batch.filePath))
        try runReingestMigrationsIfNeeded()
        // Source replacement looks rows up by source; never without its index.
        optimizeStorage()
        let parserVersion = batch.usageParserVersion ?? 1
        let stored = try storedFingerprint(tool: batch.tool, fileKey: fileKey)
        let metadataOnly = !batch.desktopQueue && (stored.map {
            $0.size == batch.size && abs($0.mtime - batch.mtime.timeIntervalSince1970) <= 1.0
        } ?? false)
        if metadataOnly, let stored, stored.usageParserVersion >= parserVersion { return }
        let floor = try detailFloorDay(for: batch.tool)
        let replacesSourceRows = Self.sourceReplacedTools.contains(batch.tool)
        let batchSource = batch.sourceKey ?? fileKey
        // While a rollup rebuild is pending, the events below the floor —
        // the days already folded into rollups — are collected per source
        // instead of being dropped.
        let stagesRollups = try !metadataOnly && replacesSourceRows && isRollupRebuildPending(batch.tool)
        var coveredSources: Set<String> = replacesSourceRows ? [batchSource] : []
        if replacesSourceRows { coveredSources.formUnion(batch.supersededSources) }
        var writtenKeys: Set<String> = []
        var changedIdentityMetadata = false
        var staged: [StagedRollupKey: StagedRollup] = [:]
        // A source of a tool whose sources still change after their day was
        // folded (`foldedSourceTools`) re-applies its folded share instead.
        let tracksFoldedShare = !metadataOnly && !stagesRollups && Self.foldedSourceTools.contains(batch.tool)
        // Pre-upgrade Grok rollups have no per-session shares. Never add
        // old CLI rows on top of those totals when a session changes.
        let legacyFloor = batch.tool == .grok && !batch.desktopQueue && tracksFoldedShare && floor != nil
            ? try scalarText("SELECT value FROM ledger_meta WHERE key = 'grok_share_floor'", []) ?? floor : nil
        var attributedDays: [String: Set<String>] = [:]
        // A scan can replace only days it read. The scanner cuts at local
        // midnight, so the same inclusive day bounds identities and shares.
        let retainedDay = batch.retainedSince.map(dayString(for:)) ?? ""
        let grokCLI = !metadataOnly && batch.tool == .grok && !batch.desktopQueue
        func acceptCLI(_ event: CostUsageScanCache.ParsedEvent, day: String, staging: Bool = false) throws {
            guard grokCLI, event.requestStatus != .failed,
                  let session = event.sessionId, !session.isEmpty,
                  let id = event.messageId, !id.isEmpty else { return }
            let table = staging ? "grok_rebuild_turns" : "grok_cli_turns"
            try run("INSERT OR REPLACE INTO \(table)(source, owner, day) VALUES(?,?,?)",
                    [.text(GrokDesktopTurn.source(session, id)), .text(batchSource), .text(day)])
        }
        try execute("BEGIN IMMEDIATE")
        do {
            if grokCLI {
                try run("DELETE FROM grok_cli_turns WHERE owner=? AND day>=?",
                        [.text(batchSource), .text(retainedDay)])
                try run("DELETE FROM grok_rebuild_turns WHERE owner=? AND day>=?",
                        [.text(batchSource), .text(retainedDay)])
            }
            let statement = metadataOnly ? nil : try prepare(Self.insertEventSQL)
            defer { sqlite3_finalize(statement) }
            let metadataUpdate = parserVersion > 1 ? try prepare(Self.updateUsageMetadataSQL) : nil
            defer { sqlite3_finalize(metadataUpdate) }
            let identityEncoder = JSONEncoder()
            // Codex and Muse use positional keys. A retention cutoff can
            // move the batch indexes even with the same file fingerprint.
            let positionalKeys = metadataOnly && (batch.tool == .codex || batch.tool == .muse)
                ? try positionalMetadataKeys(batch: batch, fileKey: fileKey, sourceKey: batchSource)
                : nil
            var localDays = Set<String>()
            for (index, priced) in batch.events.enumerated() {
                // The scan that feeds this can be abandoned by
                // `AsyncTimeout`, and a batch can be hundreds of thousands of
                // rows. Bail before writing more of them — the `ROLLBACK`
                // below leaves the ledger exactly as it was, and the file's
                // fingerprint is never recorded, so the next pass re-ingests
                // the whole batch rather than half of it.
                if Task.isCancelled { throw CancellationError() }
                let event = priced.event
                var date = event.date
                if batch.desktopQueue, let key = event.sourceKey {
                    try run("""
                        INSERT INTO grok_desktop_receipts(source, ts, day, loop) VALUES(?, ?, ?, ?)
                        ON CONFLICT(source) DO UPDATE SET loop=max(loop, excluded.loop)
                        """, [.text(key), .integer(Int64(date.timeIntervalSince1970)), .text(dayString(for: date)),
                              .integer(Int64(batch.desktopLoops[key] ?? 0))])
                    if batch.supersededSources.contains(key) { continue }
                    let first = try prepare("SELECT ts FROM grok_desktop_receipts WHERE source = ?")
                    defer { sqlite3_finalize(first) }
                    bindAll([.text(key)], to: first)
                    guard sqlite3_step(first) == SQLITE_ROW else { throw UsageLedgerError.statement }
                    date = Date(timeIntervalSince1970: sqlite3_column_double(first, 0))
                }
                let day = dayString(for: date)
                let sourceKey = replacesSourceRows ? (event.sourceKey ?? batchSource) : event.sourceKey
                if replacesSourceRows, let sourceKey { coveredSources.insert(sourceKey) }
                let cacheCreation = Int64(max(0, event.cacheCreation ?? 0))
                let cacheRead = max(0, Int64(event.cache) - cacheCreation)
                let freshInput = Int64(max(0, event.input))
                let output = Int64(max(0, event.output))
                // A scanner that could not name the harness still gets the
                // tool's default, so the column is uniform from the first
                // ingest and queries never have to special-case NULL.
                let harness = event.harness ?? Harness.defaultHarness(for: batch.tool)
                // Below the floor the detail rows have already been folded
                // into `usage_daily_rollups`; re-inserting them would double
                // count every historical day on the next full re-scan.
                if let floor, day <= floor {
                    if let legacyFloor, day <= legacyFloor {
                        // An upgrade may have reconstructed this source below
                        // the old floor. Only its own attributed days are safe
                        // to restage; skipping them would withdraw the share.
                        guard let sourceKey else { continue }
                        if attributedDays[sourceKey] == nil {
                            attributedDays[sourceKey] = try dayColumn(
                                "SELECT DISTINCT day FROM usage_source_rollups WHERE tool = ? AND source_key = ?",
                                [.text(batch.tool.rawValue), .text(sourceKey)]
                            )
                        }
                        guard attributedDays[sourceKey]?.contains(day) == true else { continue }
                    }
                    if stagesRollups || tracksFoldedShare, let sourceKey, event.requestStatus != .failed {
                        let key = StagedRollupKey(
                            source: sourceKey, day: day,
                            harness: harness?.rawValue ?? "", model: event.model
                        )
                        if batch.tool == .grok && !stagesRollups { localDays.insert(day) }
                        try acceptCLI(event, day: day, staging: stagesRollups)
                        staged[key, default: StagedRollup()].add(
                            freshInput: freshInput, output: output, cacheRead: cacheRead,
                            cacheCreation: cacheCreation, costMicros: priced.costMicros
                        )
                    }
                    continue
                }
                let timestamp = Int64(date.timeIntervalSince1970.rounded(.down))
                let key: String
                if let positionalKeys {
                    guard let savedKey = positionalKeys[index] else { continue }
                    key = savedKey
                } else {
                    key = dedupeKey(
                        event: event,
                        tool: batch.tool,
                        fileKey: fileKey,
                        sourceKey: sourceKey,
                        index: index,
                        timestamp: timestamp,
                        freshInput: freshInput,
                        output: output,
                        cacheRead: cacheRead,
                        cacheCreation: cacheCreation
                    )
                }
                let identity = try event.nativeIdentity.map {
                    String(decoding: try identityEncoder.encode($0), as: UTF8.self)
                }
                let metadata: [Binding] = [
                    identity.map(Binding.text) ?? .null,
                    event.nativeSessionId.map(Binding.text) ?? .null,
                    .integer(Int64(parserVersion))
                ]
                if let statement {
                    if replacesSourceRows { writtenKeys.insert(key) }
                    let bindings: [Binding] = [
                        .text(batch.tool.rawValue),
                        .integer(timestamp),
                        .text(day),
                        .text(event.model),
                        harness.map { Binding.text($0.rawValue) } ?? .null,
                        event.projectPath.map(Binding.text) ?? .null,
                        .integer(freshInput),
                        .integer(output),
                        .integer(cacheRead),
                        .integer(cacheCreation),
                        priced.costMicros.map(Binding.integer) ?? .null,
                        event.sessionId.map(Binding.text) ?? .null,
                        event.messageId.map(Binding.text) ?? .null,
                        event.requestId.map(Binding.text) ?? .null,
                        event.serviceTier.map(Binding.text) ?? .null,
                        event.isSidechain.map { Binding.integer($0 ? 1 : 0) } ?? .null,
                        event.pathRole.map { Binding.text($0.rawValue) } ?? .null,
                        sourceKey.map(Binding.text) ?? .null,
                        .text(key),
                        event.durationMs.map(Binding.integer) ?? .null,
                        event.firstTokenMs.map(Binding.integer) ?? .null,
                        event.reportedCostUSD == nil ? .null : .text(Self.reportedCostSource),
                        event.cacheCreation1h.map { Binding.integer(Int64($0)) } ?? .null,
                        event.requestStatus.map { Binding.text($0.rawValue) } ?? .null
                    ] + metadata
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                    bindAll(bindings, to: statement)
                    guard sqlite3_step(statement) == SQLITE_DONE else {
                        throw UsageLedgerError.statement
                    }
                    if batch.tool == .cursor || batch.tool == .grok, event.requestStatus != .failed {
                        localDays.insert(day)
                    }
                    if grokCLI {
                        // An unchanged row may win without an UPDATE. Verify
                        // the exact persisted owner before renewing its proof.
                        let winner = try scalarText("""
                            SELECT source_key FROM usage_events
                            WHERE dedupe_key=? AND tool=? AND \(Self.succeededOrUnknownSQL)
                            """, [.text(key), .text(batch.tool.rawValue)])
                        if winner == batchSource { try acceptCLI(event, day: day) }
                    }
                }
                // A fingerprint match or a losing upsert may enrich only
                // the existing winner from the same source. Keep all local
                // counting and conflict preferences on their original path.
                if let metadataUpdate, metadataOnly || sqlite3_changes(database) == 0 {
                    sqlite3_reset(metadataUpdate)
                    sqlite3_clear_bindings(metadataUpdate)
                    bindAll(metadata + [
                        .text(key), .text(batch.tool.rawValue), sourceKey.map(Binding.text) ?? .null,
                        harness.map { .text($0.rawValue) } ?? .null
                    ], to: metadataUpdate)
                    guard sqlite3_step(metadataUpdate) == SQLITE_DONE else { throw UsageLedgerError.statement }
                    changedIdentityMetadata = changedIdentityMetadata || sqlite3_changes(database) > 0
                }
            }
            for key in batch.supersededSources {
                try run("UPDATE grok_desktop_receipts SET replaced = 1 WHERE source = ?", [.text(key)])
                // A CLI winner owns the usage, but its desktop receipt still
                // excludes the editor product around the original civil day.
                if batch.desktopQueue,
                   let day = try scalarText("SELECT day FROM grok_desktop_receipts WHERE source=?", [.text(key)]) {
                    localDays.insert(day)
                }
            }
            if !metadataOnly, replacesSourceRows {
                try deleteSourceRowsMissing(
                    from: writtenKeys,
                    tool: batch.tool,
                    sources: coveredSources,
                    aboveFloor: floor,
                    retainedSince: batch.retainedSince
                )
                if tracksFoldedShare {
                    try applyFoldedShares(staged, tool: batch.tool, sources: coveredSources, retainedDay: retainedDay)
                }
                if stagesRollups {
                    try replaceStagedRollups(
                        staged,
                        coveredDays: rebuildCoverage(of: batch, floor: floor),
                        source: batchSource,
                        tool: batch.tool,
                        sources: coveredSources
                    )
                }
            }
            if batch.tool == .antigravity, batch.size >= 0 {
                try run("DELETE FROM antigravity_replay WHERE file_key = ?", [.text(fileKey)])
            }
            try run(
                """
                INSERT INTO ingested_files(tool, file_key, mtime, size, usage_parser_version) VALUES(?, ?, ?, ?, ?)
                   ON CONFLICT(tool, file_key) DO UPDATE SET
                       mtime = excluded.mtime,
                       size = excluded.size,
                       usage_parser_version = excluded.usage_parser_version
                """,
                [
                    .text(batch.tool.rawValue), .text(fileKey),
                    .real(batch.mtime.timeIntervalSince1970), .integer(batch.size), .integer(Int64(parserVersion))
                ]
            )
            for day in localDays {
                try displaceCloud(day: day, legacy: batch.tool == .cursor, desktop: batch.desktopQueue)
            }
            if let consent = batch.desktopConsent {
                try GrokDesktopHook.commit(home: consent.home, epoch: consent.epoch, requireEnabled: !batch.events.isEmpty) {
                    try execute("COMMIT")
                }
            } else {
                try execute("COMMIT")
            }
            if !metadataOnly {
                contentRevisionValue &+= 1
            } else if changedIdentityMetadata {
                capacityIdentityRevision &+= 1
                capacityUsageUpdates?.yield(())
            }
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Conflict resolution mirrors `CostUsageScanner.claudeEventWins`: the
    /// same assistant message can appear in a parent transcript and in a
    /// sidechain / subagent copy, and only one of them is a real billable
    /// request. Preference order, best first:
    ///
    /// 1. not a sidechain,
    /// 2. `pathRole == .parent` (i.e. not under `/subagents/`),
    /// 3. lexicographically smallest `source_key`.
    ///
    /// The third rule is the scanner's actual tiebreak — it keeps the
    /// winner stable no matter which file the scan walks first — so the
    /// ledger and the aggregator agree on which copy survives. Expressed as
    /// a `DO UPDATE ... WHERE`: when the incoming row loses, SQLite leaves
    /// the stored row untouched and the insert is silently dropped.
    ///
    /// One extra clause exists for the harness backfill. Rows keyed by the
    /// file digest (`f:` prefix — Codex / Gemini / Grok / AntiGravity, where
    /// the same request never appears in two files) accept an update whenever
    /// the incoming harness differs, so a re-scan that re-reads a Codex
    /// rollout's `originator` can move it either way between "Codex" and
    /// "ChatGPT Work" — both directions have been needed in practice. The
    /// Claude tuple key is deliberately excluded: there, two rows sharing a
    /// key really are duplicate copies of one request, and the preference
    /// order below must stay the only thing that decides between them.
    ///
    /// An `f:` row also takes the incoming `source_key`, so a row written
    /// before its tool's rows carried their source adopts it and becomes
    /// reachable by `deleteSourceRowsMissing`.
    ///
    /// The content clause makes an id-keyed `f:` row (Grok's: the key does
    /// not encode the tokens) take a re-read of the same source whose
    /// numbers changed. A row whose numbers did not change is left as it is,
    /// so an unchanged re-read writes nothing.
    ///
    /// The timing clause is the v5 backfill (`migrateTimingColumns`): a row
    /// re-read from the *same* source whose request timing differs — it had
    /// none yet, or the response was still streaming when it was first
    /// ingested — takes the newer read. Another file's copy of the request
    /// still has to win on the preference order.
    private static let insertEventSQL = """
        INSERT INTO usage_events(
               tool, ts, day, model, harness, project, fresh_input, output, cache_read, cache_creation,
               cost_micros, session_id, message_id, request_id, service_tier,
               is_sidechain, path_role, source_key, dedupe_key, duration_ms, first_token_ms,
               cost_source, cache_creation_1h, status, native_identity, native_session_id, usage_parser_version
           ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
           ON CONFLICT(dedupe_key) DO UPDATE SET
               tool = excluded.tool,
               ts = excluded.ts,
               day = excluded.day,
               model = excluded.model,
               harness = excluded.harness,
               project = excluded.project,
               fresh_input = excluded.fresh_input,
               output = excluded.output,
               cache_read = excluded.cache_read,
               cache_creation = excluded.cache_creation,
               cost_micros = excluded.cost_micros,
               session_id = excluded.session_id,
               message_id = excluded.message_id,
               request_id = excluded.request_id,
               service_tier = excluded.service_tier,
               is_sidechain = excluded.is_sidechain,
               path_role = excluded.path_role,
               source_key = excluded.source_key,
               duration_ms = excluded.duration_ms,
               first_token_ms = excluded.first_token_ms,
               cost_source = excluded.cost_source,
               cache_creation_1h = excluded.cache_creation_1h,
               status = excluded.status,
               native_identity = excluded.native_identity,
               native_session_id = excluded.native_session_id,
               usage_parser_version = excluded.usage_parser_version
           WHERE CASE WHEN excluded.dedupe_key LIKE 'r:%' THEN (
                   -- A guardian rollout's own copy outranks the one its
                   -- parent logged; between equals, the source re-read takes
                   -- its new reading and otherwise the smaller source wins.
                   (
                       COALESCE(excluded.path_role, 'parent') = 'subagent'
                       AND COALESCE(usage_events.path_role, 'parent') <> 'subagent'
                       AND excluded.tool = 'codex'
                   )
                OR (
                       (COALESCE(excluded.path_role, 'parent') = COALESCE(usage_events.path_role, 'parent')
                        OR excluded.tool <> 'codex')
                       AND (
                           (
                               excluded.source_key IS usage_events.source_key
                               AND (
                                   excluded.ts IS NOT usage_events.ts
                                   OR excluded.model IS NOT usage_events.model
                                   OR excluded.harness IS NOT usage_events.harness
                                   OR excluded.project IS NOT usage_events.project
                                   OR excluded.fresh_input IS NOT usage_events.fresh_input
                                   OR excluded.output IS NOT usage_events.output
                                   OR excluded.cache_read IS NOT usage_events.cache_read
                                   OR excluded.cache_creation IS NOT usage_events.cache_creation
                                   OR excluded.cache_creation_1h IS NOT usage_events.cache_creation_1h
                                   OR excluded.cost_micros IS NOT usage_events.cost_micros
                                   OR excluded.service_tier IS NOT usage_events.service_tier
                                   OR excluded.status IS NOT usage_events.status
                                   OR excluded.duration_ms IS NOT usage_events.duration_ms
                                   OR excluded.first_token_ms IS NOT usage_events.first_token_ms
                               )
                           )
                        OR COALESCE(excluded.source_key, '') < COALESCE(usage_events.source_key, '')
                       )
                   )
               ) ELSE (
               (
                   excluded.tool = 'cursor'
                   AND excluded.source_key LIKE 'cursor-event-v1-%'
                   AND excluded.source_key = usage_events.source_key
               )
            OR (
                   excluded.dedupe_key LIKE 'f:%'
                   AND excluded.harness IS NOT usage_events.harness
               )
            OR (
                   excluded.tool = 'codex'
                   AND excluded.dedupe_key LIKE 'f:%'
                   AND excluded.service_tier IS NOT usage_events.service_tier
               )
            OR (
                   excluded.dedupe_key LIKE 'f:%'
                   AND excluded.source_key IS NOT usage_events.source_key
               )
            OR (
                   excluded.dedupe_key LIKE 'f:%'
                   AND excluded.source_key IS usage_events.source_key
                   AND (
                       excluded.ts IS NOT usage_events.ts
                       OR excluded.model IS NOT usage_events.model
                       OR excluded.fresh_input IS NOT usage_events.fresh_input
                       OR excluded.output IS NOT usage_events.output
                       OR excluded.cache_read IS NOT usage_events.cache_read
                       OR excluded.cache_creation IS NOT usage_events.cache_creation
                       OR excluded.cost_micros IS NOT usage_events.cost_micros
                       OR excluded.cost_source IS NOT usage_events.cost_source
                       OR excluded.cache_creation_1h IS NOT usage_events.cache_creation_1h
                       OR excluded.status IS NOT usage_events.status
                   )
               )
            OR (
                   (
                       excluded.cache_creation_1h IS NOT usage_events.cache_creation_1h
                       OR excluded.status IS NOT usage_events.status
                   )
                   AND COALESCE(excluded.source_key, '') = COALESCE(usage_events.source_key, '')
               )
            OR (
                   excluded.project IS NOT usage_events.project
                   AND COALESCE(excluded.source_key, '') = COALESCE(usage_events.source_key, '')
               )
            OR (
                   (
                       excluded.duration_ms IS NOT usage_events.duration_ms
                       OR excluded.first_token_ms IS NOT usage_events.first_token_ms
                   )
                   AND COALESCE(excluded.source_key, '') = COALESCE(usage_events.source_key, '')
               )
            OR (CASE WHEN COALESCE(excluded.is_sidechain, 0) = 0 THEN 0 ELSE 1 END)
             < (CASE WHEN COALESCE(usage_events.is_sidechain, 0) = 0 THEN 0 ELSE 1 END)
            OR (
               (CASE WHEN COALESCE(excluded.is_sidechain, 0) = 0 THEN 0 ELSE 1 END)
             = (CASE WHEN COALESCE(usage_events.is_sidechain, 0) = 0 THEN 0 ELSE 1 END)
             AND (
                  (CASE WHEN COALESCE(excluded.path_role, 'parent') = 'parent' THEN 0 ELSE 1 END)
                < (CASE WHEN COALESCE(usage_events.path_role, 'parent') = 'parent' THEN 0 ELSE 1 END)
               OR (
                  (CASE WHEN COALESCE(excluded.path_role, 'parent') = 'parent' THEN 0 ELSE 1 END)
                = (CASE WHEN COALESCE(usage_events.path_role, 'parent') = 'parent' THEN 0 ELSE 1 END)
                AND COALESCE(excluded.source_key, '') < COALESCE(usage_events.source_key, '')
               )
             )
            )
           ) END
        """

    private struct PositionalUsageFields: Hashable {
        let timestamp: Int64
        let model: String
        let freshInput: Int64
        let output: Int64
        let cacheRead: Int64
        let cacheCreation: Int64
    }

    /// Unique field matches survive a shifted retained prefix. Identical
    /// rows within a second require the whole group of original keys to
    /// match; a partial match could assign a response ID to the wrong row.
    private func positionalMetadataKeys(
        batch: UsageEventFileBatch, fileKey: String, sourceKey: String
    ) throws -> [Int: String] {
        let statement = try prepare("""
            SELECT ts, model, fresh_input, output, cache_read, cache_creation, dedupe_key
              FROM usage_events WHERE tool = ? AND source_key = ?
            """)
        defer { sqlite3_finalize(statement) }
        bindAll([.text(batch.tool.rawValue), .text(sourceKey)], to: statement)
        var existing: [PositionalUsageFields: Set<String>] = [:]
        while true {
            try Task.checkCancellation()
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let model = columnText(statement, 1), let key = columnText(statement, 6)
            else { throw UsageLedgerError.statement }
            let fields = PositionalUsageFields(
                timestamp: sqlite3_column_int64(statement, 0), model: model,
                freshInput: sqlite3_column_int64(statement, 2), output: sqlite3_column_int64(statement, 3),
                cacheRead: sqlite3_column_int64(statement, 4), cacheCreation: sqlite3_column_int64(statement, 5)
            )
            existing[fields, default: []].insert(key)
        }

        var incoming: [PositionalUsageFields: [(index: Int, key: String)]] = [:]
        for (index, priced) in batch.events.enumerated() {
            try Task.checkCancellation()
            let event = priced.event
            let creation = Int64(max(0, event.cacheCreation ?? 0))
            let fields = PositionalUsageFields(
                timestamp: Int64(event.date.timeIntervalSince1970.rounded(.down)), model: event.model,
                freshInput: Int64(max(0, event.input)), output: Int64(max(0, event.output)),
                cacheRead: max(0, Int64(event.cache) - creation), cacheCreation: creation
            )
            guard existing[fields] != nil else { continue }
            let key = dedupeKey(
                event: event, tool: batch.tool, fileKey: fileKey, sourceKey: sourceKey, index: index,
                timestamp: fields.timestamp, freshInput: fields.freshInput, output: fields.output,
                cacheRead: fields.cacheRead, cacheCreation: fields.cacheCreation
            )
            incoming[fields, default: []].append((index, key))
        }

        var matches: [Int: String] = [:]
        for (fields, rows) in incoming {
            try Task.checkCancellation()
            guard let keys = existing[fields], keys.count == rows.count else { continue }
            if rows.count == 1 {
                matches[rows[0].index] = keys.first
            } else if keys == Set(rows.map(\.key)) {
                for row in rows { matches[row.index] = row.key }
            }
        }
        return matches
    }

    private static let updateUsageMetadataSQL = """
        UPDATE usage_events
           SET native_identity = ?1, native_session_id = ?2, usage_parser_version = ?3
         WHERE dedupe_key = ?4 AND tool = ?5 AND source_key IS ?6 AND harness IS ?7
           AND usage_parser_version <= ?3
           AND (native_identity IS NOT ?1 OR native_session_id IS NOT ?2 OR usage_parser_version IS NOT ?3)
        """

    /// A Claude request is uniquely identified by
    /// `(sessionId, messageId, requestId)` across every transcript file that
    /// copied it. Message/request ids can be reused by different sessions, so
    /// omitting the session id silently merged unrelated billable requests and
    /// made Workbench totals disagree with the CostSnapshot built by the same
    /// scan. Every other provider leaves at least one of them nil;
    /// those fall back to a digest that is stable across re-scans of the
    /// same file (hashed path + position + timestamp + model + tokens) so a
    /// re-ingest updates instead of duplicating.
    private func dedupeKey(
        event: CostUsageScanCache.ParsedEvent,
        tool: ToolType,
        fileKey: String,
        sourceKey: String?,
        index: Int,
        timestamp: Int64,
        freshInput: Int64,
        output: Int64,
        cacheRead: Int64,
        cacheCreation: Int64
    ) -> String {
        if tool == .claude,
           let messageId = event.messageId,
           let requestId = event.requestId {
            return Self.claudeDedupeKey(messageId: messageId, requestId: requestId)
        }
        if let key = Self.sharedResponseKey(event: event, tool: tool) { return key }
        if tool == .cursor,
           let sourceKey = event.sourceKey,
           sourceKey.hasPrefix("cursor-event-v1") {
            return PrivacyPreservingHash.fileComponent(
                prefix: "cursor-ledger-v1",
                rawValue: sourceKey
            )
        }
        if tool == .grok, let sourceKey, sourceKey.hasPrefix("grok-desktop-v1-") {
            return "f:" + sourceKey
        }
        if tool == .grok || tool == .devin || tool == .noQuotaHarness, let eventID = event.messageId, let sourceKey {
            // A Grok turn has an id of its own (`_meta.eventId`), unique per
            // turn and parsed once per model, so its row keeps its key — and
            // its id — however the lines around it change. A Devin response
            // is identified by its session (the source) and request id; a
            // key from its position in the database's batch moved whenever
            // another session was deleted, and could then land on that
            // session's stored row. A harness without a quota keys its rows
            // by the store's own message id the same way.
            let seed = [tool.rawValue, sourceKey, eventID, event.model]
                .map { "\($0.utf8.count):\($0)" }
                .joined(separator: "|")
            return "f:" + PrivacyPreservingHash.fileComponent(prefix: "ue-id-v1", rawValue: seed)
        }
        let seed = [
            tool.rawValue, fileKey, String(index), String(timestamp), event.model,
            String(freshInput), String(output), String(cacheRead), String(cacheCreation)
        ].joined(separator: "|")
        return "f:" + PrivacyPreservingHash.fileComponent(prefix: "ue-v1", rawValue: seed)
    }

    /// A response two files log, keyed by its own id so both copies land on
    /// one row whichever file is read first (`r:` — `insertEventSQL` gives
    /// these their own preference order):
    ///
    /// - a Codex auto-review request, in its guardian rollout and as the
    ///   `raw_response_completed` its parent wrote (the scanner marks both
    ///   with a `pathRole`);
    /// - a Claude Code model call (`model-calls/calls.jsonl.record`), keyed
    ///   by its request id, which no transcript repeats — the key only has
    ///   to stay put while the file grows.
    static func sharedResponseKey(event: CostUsageScanCache.ParsedEvent, tool: ToolType) -> String? {
        guard let identity = event.nativeIdentity, let id = identity.ids.first, identity.ids.count == 1 else { return nil }
        let prefix: String
        switch (tool, identity.kind) {
        case (.codex, "response") where event.pathRole != nil: prefix = "codex-guardian-response-v1"
        case (.claude, CostUsageScanner.claudeModelCallIdentityKind): prefix = "claude-model-call-v1"
        default: return nil
        }
        return "r:" + PrivacyPreservingHash.fileComponent(prefix: prefix, rawValue: id)
    }

    /// One API response, wherever a transcript copied it: Claude mints the
    /// message and request ids, so a session resumed, forked or compacted
    /// into another file repeats them for the same billed response. Keyed
    /// without the session, the copies meet on one row, and
    /// `insertEventSQL`'s preference order picks the one that stays — the
    /// same choice whatever order the files are read in.
    static func claudeDedupeKey(messageId: String, requestId: String) -> String {
        let tuple = [messageId, requestId]
            .map { "\($0.utf8.count):\($0)" }
            .joined(separator: "|")
        return PrivacyPreservingHash.fileComponent(prefix: "cm-v4", rawValue: tuple)
    }

    private func storedFingerprint(
        tool: ToolType,
        fileKey: String
    ) throws -> (mtime: TimeInterval, size: Int64, usageParserVersion: Int)? {
        let statement = try prepare(
            "SELECT mtime, size, usage_parser_version FROM ingested_files WHERE tool = ? AND file_key = ?"
        )
        defer { sqlite3_finalize(statement) }
        bind(.text(tool.rawValue), at: 1, to: statement)
        bind(.text(fileKey), at: 2, to: statement)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw UsageLedgerError.statement }
        return (sqlite3_column_double(statement, 0), sqlite3_column_int64(statement, 1),
                Int(sqlite3_column_int(statement, 2)))
    }

    /// Make a re-read source's rows *replace* the ones it produced before,
    /// instead of adding to them.
    ///
    /// Most rows are keyed by a digest of (file, position, timestamp, model,
    /// tokens), so an unchanged request upserts in place — but a request the
    /// parser now reads differently (Codex's resumed-thread first request,
    /// a Grok turn read from `turn_completed` instead of the context size, a
    /// Mistral Vibe session that grew) gets a new key, and the old row would
    /// otherwise stay next to it forever. After a batch is written, every row
    /// of the batch's sources that the batch no longer produced is stale and
    /// is deleted. Ids of the rows that did not change are kept.
    ///
    /// Bounded on purpose: only `tool` (a source key never reaches another
    /// tool), only the sources this batch covers, only rows above the detail
    /// floor (below it they are folded into rollups and are not rows any
    /// more), and never a row older than the scanner's retention cutoff —
    /// the scanner leaves those out by choice, not because the source lost
    /// them. Runs inside `ingest`'s transaction.
    private func deleteSourceRowsMissing(
        from writtenKeys: Set<String>,
        tool: ToolType,
        sources: Set<String>,
        aboveFloor floor: String?,
        retainedSince: Date?
    ) throws {
        let select = try prepare(
            "SELECT id, dedupe_key, day, ts FROM usage_events WHERE tool = ? AND source_key = ?"
        )
        let retainedFrom = retainedSince.map { Int64($0.timeIntervalSince1970.rounded(.down)) }
        var stale: [Int64] = []
        do {
            defer { sqlite3_finalize(select) }
            for source in sources.sorted() {
                sqlite3_reset(select)
                sqlite3_clear_bindings(select)
                bind(.text(tool.rawValue), at: 1, to: select)
                bind(.text(source), at: 2, to: select)
                while true {
                    let step = sqlite3_step(select)
                    if step == SQLITE_DONE { break }
                    guard step == SQLITE_ROW else { throw UsageLedgerError.statement }
                    let key = columnText(select, 1) ?? ""
                    let day = columnText(select, 2) ?? ""
                    if let floor, day <= floor { continue }
                    if let retainedFrom, sqlite3_column_int64(select, 3) < retainedFrom { continue }
                    if !writtenKeys.contains(key) { stale.append(sqlite3_column_int64(select, 0)) }
                }
            }
        }
        guard !stale.isEmpty else { return }
        let delete = try prepare("DELETE FROM usage_events WHERE id = ?")
        defer { sqlite3_finalize(delete) }
        for id in stale {
            sqlite3_reset(delete)
            sqlite3_clear_bindings(delete)
            bind(.integer(id), at: 1, to: delete)
            guard sqlite3_step(delete) == SQLITE_DONE else { throw UsageLedgerError.statement }
        }
    }

    // MARK: - Re-ingest migrations

    /// One-time re-ingest for the Codex thread-counter fix
    /// (`CostUsageScanner.codexParserVersion` 1): the first request of a
    /// resumed / forked rollout used to be stored with the whole thread
    /// history as its tokens.
    ///
    /// Rows written before Codex rows carried `source_key` cannot be
    /// matched to the rollout they came from, so the per-source replacement
    /// above cannot reach them. They are detail rows only — the last
    /// `detailDays` — and every one of them is re-derived from its rollout
    /// by the next scan once the rollouts' ingest fingerprints are dropped.
    /// Both happen in one transaction with the marker, so the step is
    /// atomic and runs once; an interrupted re-ingest simply resumes with
    /// the files whose fingerprint is still missing. `usage_daily_rollups`
    /// are left alone: days already folded there have no detail to rebuild
    /// them from, and the detail floor keeps a re-scan from adding to them.
    static let codexThreadCounterReingestKey = "codex_thread_counter_v1"
    /// Grok Build read from `turn_completed.usage`
    /// (`CostUsageScanner.grokParserVersion` 1). Every Grok row before it
    /// came from differencing the context size and has no `source_key`.
    /// Drops them and the Grok fingerprints, and — because the days already
    /// folded into rollups were computed the same wrong way — marks Grok's
    /// rollups for a rebuild from the logs (`finishRollupRebuildIfPending`).
    static let grokTurnUsageReingestKey = "grok_turn_usage_v1"
    /// Mistral Vibe dated at `start_time` and replaced per session
    /// (`CostUsageScanner.mistralVibeParserVersion` 1). Each time a session
    /// grew, the old rule left its previous snapshot row beside the new one,
    /// so the rows and the rollups made from them over-count; same repair.
    static let mistralVibeSessionReingestKey = "mistral_vibe_session_v1"
    /// AntiGravity's `.db` fields read by what they hold
    /// (`CostUsageScanner.antigravityDBParserVersion` 4): output was counted
    /// twice and cache reads differenced. The detail rows are dropped and
    /// re-derived; rollups are left alone — AntiGravity keeps only a few
    /// days of conversations, so the folded days have nothing to rebuild
    /// them from.
    static let antigravityFieldsReingestKey = "antigravity_fields_v1"
    /// Re-read unchanged databases once. Only replace rows for readable sources.
    static let antigravityStepDateReingestKey = "antigravity_model_step_clock_v1"
    /// AntiGravity requests are named by their routed model id when the
    /// label names no price row (`CostUsageScanner.antigravityDBParserVersion`
    /// 7). The name is part of a row's identity, so unchanged databases are
    /// read once more: each row the parse still produces is written under
    /// its exact name and the row it replaces is removed with its source.
    static let antigravityRoutedModelReingestKey = "antigravity_routed_model_v1"
    /// Muse Code, Devin and Gemini CLI join source replacement with their
    /// numbers unchanged: dropping their fingerprints makes the next scan
    /// re-ingest each source, and every row the parse still produces
    /// adopts its `source_key` in place. Nothing is deleted.
    static let sourceKeyBackfillKey = "source_key_backfill_v1"
    /// Mistral Vibe's folded days learn which session put what in them
    /// (`usage_source_rollups`), so a session that keeps growing after its
    /// start day was folded updates that day instead of freezing it. The
    /// shares can only be learned from the logs: one more rebuild of the
    /// tool's rollups, which records them as it goes.
    static let mistralVibeFoldedShareKey = "mistral_vibe_folded_share_v1"
    /// Devin rows are keyed by session and request, not by their position in
    /// the database's batch. Rows that predate `source_key` are dropped with
    /// Devin's fingerprints, and the next scan re-derives every row under its
    /// new key (source replacement removes the old-key ones).
    static let devinSessionKeyReingestKey = "devin_session_key_v1"
    /// Gemini CLI drops telemetry requests its chat files already record
    /// (`CostUsageScanner.scanGemini`). Dropping the fingerprints makes the
    /// next scan re-send the telemetry log, whose replaced batch removes the
    /// duplicates.
    static let geminiDualSourceKey = "gemini_dual_source_v1"
    /// Codex counted from `token_usage_record` and priced at the tier the
    /// thread ran on (`CostUsageScanner.codexParserVersion` 2). The parse
    /// changes but the rollouts do not, so their fingerprints are dropped
    /// for the ledger to take the re-read; source replacement swaps the rows.
    static let codexUsageRecordKey = "codex_usage_record_v1"
    /// Grok turns that ended in an error become failed requests
    /// (`grokParserVersion` 2); same reason to drop the fingerprints.
    static let requestStatusKey = "request_status_v1"
    /// A Codex usage record takes the tier its paired `token_count` named
    /// (`CostUsageScanner.codexParserVersion` 3); same reason to drop the
    /// fingerprints.
    static let codexRecordTierKey = "codex_record_tier_v1"
    /// Codex auto-review requests read from the parent's
    /// `raw_response_completed` and keyed by response id, and compacted
    /// rollouts' carried-in snapshot dropped
    /// (`CostUsageScanner.codexParserVersion` 5); same reason to drop the
    /// fingerprints. Source replacement removes each rollout's old rows.
    static let codexGuardianCopyKey = "codex_guardian_copy_v1"
    /// Every stored cost is recomputed once with this release's pricing
    /// rules — long-context tiers billed per whole request, one-hour Claude
    /// cache writes, AntiGravity at its Gemini / Claude list prices — by
    /// forgetting the pricing revision the ledger was last priced at.
    static let pricingRulesKey = "pricing_rules_v2"

    /// The rows each one-time re-ingest drops: one tool's rows that predate
    /// `source_key`, which no source can replace.
    private struct ReingestMigration {
        let key: String
        let tool: ToolType
        let dropsUnsourcedRows: Bool
        let rebuildsRollups: Bool
    }

    private static let reingestMigrations: [ReingestMigration] = [
        ReingestMigration(key: codexThreadCounterReingestKey, tool: .codex,
                          dropsUnsourcedRows: true, rebuildsRollups: false),
        ReingestMigration(key: grokTurnUsageReingestKey, tool: .grok,
                          dropsUnsourcedRows: true, rebuildsRollups: true),
        ReingestMigration(key: mistralVibeSessionReingestKey, tool: .mistralVibe,
                          dropsUnsourcedRows: true, rebuildsRollups: true),
        ReingestMigration(key: antigravityFieldsReingestKey, tool: .antigravity,
                          dropsUnsourcedRows: true, rebuildsRollups: false),
        ReingestMigration(key: antigravityStepDateReingestKey, tool: .antigravity,
                          dropsUnsourcedRows: false, rebuildsRollups: false),
        ReingestMigration(key: antigravityRoutedModelReingestKey, tool: .antigravity,
                          dropsUnsourcedRows: false, rebuildsRollups: false),
        ReingestMigration(key: sourceKeyBackfillKey + ":muse", tool: .muse,
                          dropsUnsourcedRows: false, rebuildsRollups: false),
        ReingestMigration(key: sourceKeyBackfillKey + ":devin", tool: .devin,
                          dropsUnsourcedRows: false, rebuildsRollups: false),
        ReingestMigration(key: sourceKeyBackfillKey + ":gemini", tool: .gemini,
                          dropsUnsourcedRows: false, rebuildsRollups: false),
        ReingestMigration(key: mistralVibeFoldedShareKey, tool: .mistralVibe,
                          dropsUnsourcedRows: false, rebuildsRollups: true),
        ReingestMigration(key: devinSessionKeyReingestKey, tool: .devin,
                          dropsUnsourcedRows: true, rebuildsRollups: false),
        ReingestMigration(key: geminiDualSourceKey, tool: .gemini,
                          dropsUnsourcedRows: false, rebuildsRollups: false),
        ReingestMigration(key: codexUsageRecordKey, tool: .codex,
                          dropsUnsourcedRows: false, rebuildsRollups: false),
        ReingestMigration(key: requestStatusKey + ":grok", tool: .grok,
                          dropsUnsourcedRows: false, rebuildsRollups: false),
        ReingestMigration(key: "codex_response_tier_v2", tool: .codex,
                          dropsUnsourcedRows: false, rebuildsRollups: false),
        ReingestMigration(key: codexRecordTierKey, tool: .codex,
                          dropsUnsourcedRows: false, rebuildsRollups: false),
        ReingestMigration(key: codexGuardianCopyKey, tool: .codex,
                          dropsUnsourcedRows: false, rebuildsRollups: false)
    ]
    private var didCheckReingestMigrations = false
    /// Tools with a batch that failed to ingest during the current pass.
    private var passIngestFailures: Set<ToolType> = []

    /// Kept for the Codex tests that call it by name.
    func reingestCodexForThreadCounterIfNeeded() throws {
        try runReingestMigrationsIfNeeded()
    }

    /// Run every pending one-time re-ingest, each in its own transaction
    /// with its own marker, so each is atomic and runs exactly once: either
    /// the rows are dropped, the fingerprints cleared and the marker written
    /// together, or none of it is and the next ingest tries again. A re-ingest
    /// interrupted after that resumes by itself — the files whose fingerprint
    /// is still missing are ingested on the next pass.
    ///
    /// Deliberately not in `initialize`: deleting a month of rows on a large
    /// ledger is real work, and `initialize` runs on the main thread at
    /// launch. It runs on the actor, before the first ingest.
    func runReingestMigrationsIfNeeded() throws {
        guard !didCheckReingestMigrations, let database else { return }
        try rekeyClaudeRowsByMessageIfNeeded()
        if Self.storedMetaValue(database, Self.pricingRulesKey) == nil {
            try execute("BEGIN IMMEDIATE")
            do {
                try run("DELETE FROM ledger_meta WHERE key = ?", [.text(Self.pricingRevisionKey)])
                try run(
                    "INSERT INTO ledger_meta(key, value) VALUES(?, '1') ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    [.text(Self.pricingRulesKey)]
                )
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }
        for migration in Self.reingestMigrations
        where Self.storedMetaValue(database, migration.key) == nil {
            try execute("BEGIN IMMEDIATE")
            do {
                var deletedRows: Int32 = 0
                if migration.dropsUnsourcedRows {
                    try run(
                        "DELETE FROM usage_events WHERE tool = ? AND source_key IS NULL",
                        [.text(migration.tool.rawValue)]
                    )
                    deletedRows = sqlite3_changes(database)
                }
                try run("DELETE FROM ingested_files WHERE tool = ?", [.text(migration.tool.rawValue)])
                if migration.rebuildsRollups {
                    if migration.tool == .grok { try execute("DELETE FROM grok_rebuild_turns") }
                    try run("DELETE FROM usage_rollup_rebuild WHERE tool = ?", [.text(migration.tool.rawValue)])
                    try run("DELETE FROM usage_rollup_rebuild_days WHERE tool = ?", [.text(migration.tool.rawValue)])
                    try run("DELETE FROM usage_source_rollups WHERE tool = ?", [.text(migration.tool.rawValue)])
                    // Only a ledger that already folded days of this tool
                    // has rollups to rebuild.
                    try run(
                        """
                        INSERT INTO ledger_meta(key, value)
                             SELECT ?, '1'
                              WHERE EXISTS(SELECT 1 FROM usage_daily_rollups WHERE tool = ?)
                           ON CONFLICT(key) DO UPDATE SET value = excluded.value
                        """,
                        [
                            .text(Self.rollupRebuildPendingPrefix + migration.tool.rawValue),
                            .text(migration.tool.rawValue)
                        ]
                    )
                }
                try run(
                    """
                    INSERT INTO ledger_meta(key, value) VALUES(?, '1')
                       ON CONFLICT(key) DO UPDATE SET value = excluded.value
                    """,
                    [.text(migration.key)]
                )
                try execute("COMMIT")
                if deletedRows > 0 { contentRevisionValue &+= 1 }
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }
        didCheckReingestMigrations = true
    }

    /// Claude rows were keyed by (session, message, request), so a response
    /// a resumed, forked or compacted session copied into its own file was
    /// stored — and billed — once per session. Re-key every row by
    /// (message, request) in place: where copies now share a key, the
    /// preferred one stays (`insertEventSQL`'s order: not a sidechain, the
    /// parent transcript, the smaller source key, then the older row) and
    /// the others go. Nothing is re-derived, so no row whose transcript is
    /// gone is lost. Claude's fingerprints are dropped too, so the next scan
    /// re-reads every transcript for the one-hour cache-write split and the
    /// refused requests (`CostUsageScanner.claudeParserVersion` 1). One
    /// transaction with its marker; it runs once.
    static let claudeMessageKeyMigrationKey = "claude_message_key_v1"

    private func rekeyClaudeRowsByMessageIfNeeded() throws {
        guard let database, Self.storedMetaValue(database, Self.claudeMessageKeyMigrationKey) == nil else { return }
        struct Row {
            let id: Int64
            let sidechain: Bool
            let parent: Bool
            let source: String
        }
        try execute("BEGIN IMMEDIATE")
        do {
            var groups: [String: [Row]] = [:]
            let select = try prepare(
                """
                SELECT id, message_id, request_id, COALESCE(is_sidechain, 0),
                       COALESCE(path_role, 'parent'), COALESCE(source_key, '')
                  FROM usage_events
                 WHERE tool = 'claude' AND message_id IS NOT NULL AND request_id IS NOT NULL
                """
            )
            do {
                defer { sqlite3_finalize(select) }
                while true {
                    let step = sqlite3_step(select)
                    if step == SQLITE_DONE { break }
                    guard step == SQLITE_ROW else { throw UsageLedgerError.statement }
                    guard let message = columnText(select, 1), let request = columnText(select, 2) else { continue }
                    groups[Self.claudeDedupeKey(messageId: message, requestId: request), default: []].append(Row(
                        id: sqlite3_column_int64(select, 0),
                        sidechain: sqlite3_column_int64(select, 3) != 0,
                        parent: columnText(select, 4) == "parent",
                        source: columnText(select, 5) ?? ""
                    ))
                }
            }
            let delete = try prepare("DELETE FROM usage_events WHERE id = ?")
            defer { sqlite3_finalize(delete) }
            let update = try prepare("UPDATE usage_events SET dedupe_key = ? WHERE id = ?")
            defer { sqlite3_finalize(update) }
            var removed = 0
            for (key, rows) in groups {
                let ordered = rows.sorted {
                    ($0.sidechain ? 1 : 0, $0.parent ? 0 : 1, $0.source, $0.id)
                        < ($1.sidechain ? 1 : 0, $1.parent ? 0 : 1, $1.source, $1.id)
                }
                for loser in ordered.dropFirst() {
                    sqlite3_reset(delete)
                    sqlite3_clear_bindings(delete)
                    bind(.integer(loser.id), at: 1, to: delete)
                    guard sqlite3_step(delete) == SQLITE_DONE else { throw UsageLedgerError.statement }
                    removed += 1
                }
                sqlite3_reset(update)
                sqlite3_clear_bindings(update)
                bindAll([.text(key), .integer(ordered[0].id)], to: update)
                guard sqlite3_step(update) == SQLITE_DONE else { throw UsageLedgerError.statement }
            }
            try run("DELETE FROM ingested_files WHERE tool = ?", [.text(ToolType.claude.rawValue)])
            try run(
                """
                INSERT INTO ledger_meta(key, value) VALUES(?, '1')
                   ON CONFLICT(key) DO UPDATE SET value = excluded.value
                """,
                [.text(Self.claudeMessageKeyMigrationKey)]
            )
            try execute("COMMIT")
            if removed > 0 { contentRevisionValue &+= 1 }
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    // MARK: - Rollup rebuild

    /// Whether `tool`'s daily rollups wait for a rebuild from its logs.
    func isRollupRebuildPending(_ tool: ToolType) throws -> Bool {
        try scalarText(
            "SELECT value FROM ledger_meta WHERE key = ?",
            [.text(Self.rollupRebuildPendingPrefix + tool.rawValue)]
        ) != nil
    }

    private struct StagedRollupKey: Hashable {
        let source: String
        let day: String
        let harness: String
        let model: String
    }

    private struct StagedRollup {
        var requests: Int64 = 0
        var freshInput: Int64 = 0
        var output: Int64 = 0
        var cacheRead: Int64 = 0
        var cacheCreation: Int64 = 0
        var costMicros: Int64 = 0
        var unpriced: Int64 = 0

        func minus(_ other: StagedRollup) -> StagedRollup {
            StagedRollup(
                requests: requests - other.requests, freshInput: freshInput - other.freshInput,
                output: output - other.output, cacheRead: cacheRead - other.cacheRead,
                cacheCreation: cacheCreation - other.cacheCreation,
                costMicros: costMicros - other.costMicros, unpriced: unpriced - other.unpriced
            )
        }

        var isZero: Bool {
            requests == 0 && freshInput == 0 && output == 0 && cacheRead == 0
                && cacheCreation == 0 && costMicros == 0 && unpriced == 0
        }

        mutating func add(
            freshInput: Int64, output: Int64, cacheRead: Int64,
            cacheCreation: Int64, costMicros: Int64?
        ) {
            requests += 1
            self.freshInput += freshInput
            self.output += output
            self.cacheRead += cacheRead
            self.cacheCreation += cacheCreation
            if let costMicros { self.costMicros += costMicros } else { unpriced += 1 }
        }
    }

    /// The folded days (at or below `floor`) a rebuilt source covers: from
    /// its first event to its last write — the same span the scanner's
    /// `ScanCoverageRecorder` reports. A source with no events covers none.
    /// A covered day the corrected parse left empty must lose the source's
    /// old share: a Mistral Vibe session used to be dated at its last save,
    /// so its old rollup sits on the end day while the corrected event is on
    /// the start day.
    private func rebuildCoverage(of batch: UsageEventFileBatch, floor: String?) -> Set<String> {
        guard let floor,
              let first = batch.events.lazy.map(\.event.date).min()
        else { return [] }
        var days: Set<String> = []
        var day = calendar.startOfDay(for: first)
        let last = calendar.startOfDay(for: max(first, batch.mtime))
        while day <= last {
            let key = dayString(for: day)
            if key > floor { break }
            days.insert(key)
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return days
    }

    /// Replace the staged rollup rows and covered days of `sources` with
    /// this batch's: a source re-read during the rebuild stands for itself
    /// once, not once per read. Inside `ingest`'s transaction, so a source's
    /// staged rows and its ingest fingerprint are committed together — the
    /// rebuild resumes after an interruption without re-reading what it
    /// staged.
    private func replaceStagedRollups(
        _ staged: [StagedRollupKey: StagedRollup],
        coveredDays: Set<String>,
        source: String,
        tool: ToolType,
        sources: Set<String>
    ) throws {
        for table in ["usage_rollup_rebuild", "usage_rollup_rebuild_days"] {
            let delete = try prepare("DELETE FROM \(table) WHERE tool = ? AND source_key = ?")
            defer { sqlite3_finalize(delete) }
            for source in sources.sorted() {
                sqlite3_reset(delete)
                sqlite3_clear_bindings(delete)
                bind(.text(tool.rawValue), at: 1, to: delete)
                bind(.text(source), at: 2, to: delete)
                guard sqlite3_step(delete) == SQLITE_DONE else { throw UsageLedgerError.statement }
            }
        }
        if !coveredDays.isEmpty {
            let insert = try prepare(
                "INSERT OR IGNORE INTO usage_rollup_rebuild_days(tool, source_key, day) VALUES(?, ?, ?)"
            )
            defer { sqlite3_finalize(insert) }
            for day in coveredDays.sorted() {
                sqlite3_reset(insert)
                sqlite3_clear_bindings(insert)
                bindAll([.text(tool.rawValue), .text(source), .text(day)], to: insert)
                guard sqlite3_step(insert) == SQLITE_DONE else { throw UsageLedgerError.statement }
            }
        }
        guard !staged.isEmpty else { return }
        let insert = try prepare(
            """
            INSERT INTO usage_rollup_rebuild(
                   tool, source_key, day, harness, model, requests, fresh_input, output,
                   cache_read, cache_creation, cost_micros, unpriced
               ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        )
        defer { sqlite3_finalize(insert) }
        for (key, value) in staged {
            sqlite3_reset(insert)
            sqlite3_clear_bindings(insert)
            bindAll([
                .text(tool.rawValue), .text(key.source), .text(key.day), .text(key.harness),
                .text(key.model), .integer(value.requests), .integer(value.freshInput),
                .integer(value.output), .integer(value.cacheRead), .integer(value.cacheCreation),
                .integer(value.costMicros), .integer(value.unpriced)
            ], to: insert)
            guard sqlite3_step(insert) == SQLITE_DONE else { throw UsageLedgerError.statement }
        }
    }

    /// Tools whose one source can still change after the day it is dated
    /// on was folded into rollups. A Mistral Vibe session is one event
    /// dated at its start that keeps growing for as long as the session
    /// runs. A Grok desktop stop can be revised or replaced by delayed
    /// CLI usage. For these tools the ledger keeps each source's share of a
    /// folded day (`usage_source_rollups`), so a re-read source moves the
    /// day's rollup by the difference.
    static let foldedSourceTools: Set<ToolType> = [.mistralVibe, .grok]

    /// Each source's share of the detail rows being folded, recorded beside
    /// the rollup they are folded into. Same predicate as `rollupSQL`.
    private static func sourceShareFoldSQL(_ scope: String) -> String {
        """
        INSERT INTO usage_source_rollups(
               tool, source_key, day, harness, model, requests, fresh_input, output,
               cache_read, cache_creation, cost_micros, unpriced
           )
           SELECT tool, source_key, day, COALESCE(harness, \(defaultHarnessCaseSQL())), model, COUNT(*),
                  COALESCE(SUM(fresh_input), 0), COALESCE(SUM(output), 0),
                  COALESCE(SUM(cache_read), 0), COALESCE(SUM(cache_creation), 0),
                  COALESCE(SUM(cost_micros), 0),
                  SUM(CASE WHEN cost_micros IS NULL THEN 1 ELSE 0 END)
             FROM usage_events
            WHERE (\(scope)) AND source_key IS NOT NULL AND \(succeededOrUnknownSQL)
              AND (tool IN (\(foldedSourceTools.map { "'\($0.rawValue)'" }.sorted().joined(separator: ", ")))
                   OR \(CursorCloud.rows))
            GROUP BY tool, source_key, day, COALESCE(harness, \(defaultHarnessCaseSQL())), model
           ON CONFLICT(tool, source_key, day, harness, model) DO UPDATE SET
               requests = usage_source_rollups.requests + excluded.requests,
               fresh_input = usage_source_rollups.fresh_input + excluded.fresh_input,
               output = usage_source_rollups.output + excluded.output,
               cache_read = usage_source_rollups.cache_read + excluded.cache_read,
               cache_creation = usage_source_rollups.cache_creation + excluded.cache_creation,
               cost_micros = usage_source_rollups.cost_micros + excluded.cost_micros,
               unpriced = usage_source_rollups.unpriced + excluded.unpriced
        """
    }

    /// Move the folded days of `sources` from the shares they last recorded
    /// to what this batch says they are now, and record the new shares. A
    /// share that is gone takes its old amount out of the rollup; a rollup
    /// row left with nothing in it is deleted. Inside `ingest`'s
    /// transaction, so a source's rollup change and its fingerprint commit
    /// together, and a repeat of the same batch changes nothing.
    private func applyFoldedShares(
        _ staged: [StagedRollupKey: StagedRollup],
        tool: ToolType,
        sources: Set<String>,
        retainedDay: String
    ) throws {
        var previous: [StagedRollupKey: StagedRollup] = [:]
        let select = try prepare(
            """
            SELECT day, harness, model, requests, fresh_input, output, cache_read,
                   cache_creation, cost_micros, unpriced
              FROM usage_source_rollups WHERE tool = ? AND source_key = ? AND day >= ?
            """
        )
        do {
            defer { sqlite3_finalize(select) }
            for source in sources.sorted() {
                sqlite3_reset(select)
                sqlite3_clear_bindings(select)
                bindAll([.text(tool.rawValue), .text(source), .text(retainedDay)], to: select)
                while true {
                    let step = sqlite3_step(select)
                    if step == SQLITE_DONE { break }
                    guard step == SQLITE_ROW else { throw UsageLedgerError.statement }
                    let key = StagedRollupKey(
                        source: source, day: columnText(select, 0) ?? "",
                        harness: columnText(select, 1) ?? "", model: columnText(select, 2) ?? ""
                    )
                    previous[key] = StagedRollup(
                        requests: sqlite3_column_int64(select, 3),
                        freshInput: sqlite3_column_int64(select, 4),
                        output: sqlite3_column_int64(select, 5),
                        cacheRead: sqlite3_column_int64(select, 6),
                        cacheCreation: sqlite3_column_int64(select, 7),
                        costMicros: sqlite3_column_int64(select, 8),
                        unpriced: sqlite3_column_int64(select, 9)
                    )
                }
            }
        }
        let current = staged.filter { $0.key.day >= retainedDay && sources.contains($0.key.source) }
        guard !previous.isEmpty || !current.isEmpty else { return }
        let adjust = try prepare(
            """
            INSERT INTO usage_daily_rollups(
                   day, tool, harness, model, requests, fresh_input, output,
                   cache_read, cache_creation, cost_micros, unpriced
               ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
               ON CONFLICT(day, tool, harness, model) DO UPDATE SET
                   requests = usage_daily_rollups.requests + excluded.requests,
                   fresh_input = usage_daily_rollups.fresh_input + excluded.fresh_input,
                   output = usage_daily_rollups.output + excluded.output,
                   cache_read = usage_daily_rollups.cache_read + excluded.cache_read,
                   cache_creation = usage_daily_rollups.cache_creation + excluded.cache_creation,
                   cost_micros = usage_daily_rollups.cost_micros + excluded.cost_micros,
                   unpriced = usage_daily_rollups.unpriced + excluded.unpriced
            """
        )
        do {
            defer { sqlite3_finalize(adjust) }
            for key in Set(previous.keys).union(current.keys) {
                let delta = (current[key] ?? StagedRollup()).minus(previous[key] ?? StagedRollup())
                guard !delta.isZero else { continue }
                sqlite3_reset(adjust)
                sqlite3_clear_bindings(adjust)
                bindAll([
                    .text(key.day), .text(tool.rawValue), .text(key.harness), .text(key.model),
                    .integer(delta.requests), .integer(delta.freshInput), .integer(delta.output),
                    .integer(delta.cacheRead), .integer(delta.cacheCreation),
                    .integer(delta.costMicros), .integer(delta.unpriced)
                ], to: adjust)
                guard sqlite3_step(adjust) == SQLITE_DONE else { throw UsageLedgerError.statement }
            }
        }
        try run(
            """
            DELETE FROM usage_daily_rollups
             WHERE tool = ? AND requests <= 0 AND fresh_input <= 0 AND output <= 0
               AND cache_read <= 0 AND cache_creation <= 0 AND cost_micros <= 0 AND failed <= 0
            """,
            [.text(tool.rawValue)]
        )
        let delete = try prepare("DELETE FROM usage_source_rollups WHERE tool = ? AND source_key = ? AND day >= ?")
        do {
            defer { sqlite3_finalize(delete) }
            for source in sources.sorted() {
                sqlite3_reset(delete)
                sqlite3_clear_bindings(delete)
                bindAll([.text(tool.rawValue), .text(source), .text(retainedDay)], to: delete)
                guard sqlite3_step(delete) == SQLITE_DONE else { throw UsageLedgerError.statement }
            }
        }
        let insert = try prepare(
            """
            INSERT INTO usage_source_rollups(
                   tool, source_key, day, harness, model, requests, fresh_input, output,
                   cache_read, cache_creation, cost_micros, unpriced
               ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        )
        defer { sqlite3_finalize(insert) }
        for (key, value) in current {
            sqlite3_reset(insert)
            sqlite3_clear_bindings(insert)
            bindAll([
                .text(tool.rawValue), .text(key.source), .text(key.day), .text(key.harness),
                .text(key.model), .integer(value.requests), .integer(value.freshInput),
                .integer(value.output), .integer(value.cacheRead), .integer(value.cacheCreation),
                .integer(value.costMicros), .integer(value.unpriced)
            ], to: insert)
            guard sqlite3_step(insert) == SQLITE_DONE else { throw UsageLedgerError.statement }
        }
    }

    /// Finish a pending rollup rebuild for `tool` after a complete pass.
    ///
    /// During the rebuild every source of the tool is re-ingested once (its
    /// fingerprint was dropped by the migration that started it); the events
    /// that fall on days already folded into rollups are staged per source
    /// instead of being dropped, and the folded days each source spans are
    /// recorded. Meanwhile `rollupAndPrune` leaves the tool's detail rows and
    /// floor alone, so staged days and detail days cannot overlap.
    ///
    /// When a complete pass has seen every source, each day a surviving log
    /// covers or produced events for gets the staged totals in place of the
    /// rollups **of the tool's own harness** (`Harness.defaultHarness(for:)`,
    /// plus the pre-dimension `''`): a covered day the corrected parse left
    /// empty loses its old total. Rows of any other harness under the same
    /// tool are never touched. A day is left exactly as it was when its old
    /// rows cannot be told apart from another source's (`ambiguousRebuildDays`)
    /// or when no surviving log covers it. One transaction: the old rollups,
    /// the staging and the pending marker go together or not at all, and a
    /// repeat finds no marker and does nothing.
    func finishRollupRebuildIfPending(_ tool: ToolType) throws {
        guard try isRollupRebuildPending(tool) else { return }
        let ownHarnesses = [Harness.defaultHarness(for: tool)?.rawValue ?? "", ""]
        try execute("BEGIN IMMEDIATE")
        do {
            let toolBinding = Binding.text(tool.rawValue)
            let candidates = try dayColumn(
                """
                SELECT day FROM usage_rollup_rebuild WHERE tool = ?
                UNION SELECT day FROM usage_rollup_rebuild_days WHERE tool = ?
                """,
                [toolBinding, toolBinding]
            )
            let ambiguous = try ambiguousRebuildDays(tool, ownHarnesses: ownHarnesses)
            for day in candidates.subtracting(ambiguous).sorted() {
                // A staged identity can supersede a desktop stop only when
                // its day is actually published by this transaction.
                if tool == .grok {
                    if let hasDesktop = try scalarText("""
                        SELECT MAX(source_key GLOB 'grok-desktop-v1-*')
                        FROM usage_rollup_rebuild WHERE tool=? AND day=? AND requests>0
                        """, [toolBinding, .text(day)]) {
                        try displaceCloud(day: day, legacy: false, desktop: hasDesktop == "1")
                    }
                    try run("""
                        INSERT OR REPLACE INTO grok_cli_turns(source, owner, day)
                        SELECT source, owner, day FROM grok_rebuild_turns WHERE day = ?
                        """, [.text(day)])
                }
                try run(
                    "DELETE FROM usage_daily_rollups WHERE tool = ? AND day = ? AND harness IN (?, ?)",
                    [toolBinding, .text(day), .text(ownHarnesses[0]), .text(ownHarnesses[1])]
                )
                try run(
                    """
                    INSERT INTO usage_daily_rollups(
                           day, tool, harness, model, requests, fresh_input, output,
                           cache_read, cache_creation, cost_micros, unpriced
                       )
                       SELECT day, tool, harness, model, SUM(requests), SUM(fresh_input),
                              SUM(output), SUM(cache_read), SUM(cache_creation),
                              SUM(cost_micros), SUM(unpriced)
                         FROM usage_rollup_rebuild WHERE tool = ? AND day = ?
                        GROUP BY day, tool, harness, model
                       ON CONFLICT(day, tool, harness, model) DO UPDATE SET
                           requests = excluded.requests,
                           fresh_input = excluded.fresh_input,
                           output = excluded.output,
                           cache_read = excluded.cache_read,
                           cache_creation = excluded.cache_creation,
                           cost_micros = excluded.cost_micros,
                           unpriced = excluded.unpriced
                    """,
                    [toolBinding, .text(day)]
                )
            }
            if Self.foldedSourceTools.contains(tool) {
                // A skipped day kept its original total. Never publish a
                // withdrawable share for usage that did not enter that total.
                for day in candidates.intersection(ambiguous) {
                    try run("DELETE FROM usage_rollup_rebuild WHERE tool = ? AND day = ?",
                            [toolBinding, .text(day)])
                }
                try run("DELETE FROM usage_source_rollups WHERE tool = ?", [toolBinding])
                try run(
                    """
                    INSERT INTO usage_source_rollups(
                           tool, source_key, day, harness, model, requests, fresh_input, output,
                           cache_read, cache_creation, cost_micros, unpriced
                       )
                       SELECT tool, source_key, day, harness, model, requests, fresh_input, output,
                              cache_read, cache_creation, cost_micros, unpriced
                         FROM usage_rollup_rebuild WHERE tool = ?
                    """,
                    [toolBinding]
                )
            }
            if tool == .grok { try execute("DELETE FROM grok_rebuild_turns") }
            try run("DELETE FROM usage_rollup_rebuild WHERE tool = ?", [toolBinding])
            try run("DELETE FROM usage_rollup_rebuild_days WHERE tool = ?", [toolBinding])
            try run(
                "DELETE FROM ledger_meta WHERE key = ?",
                [.text(Self.rollupRebuildPendingPrefix + tool.rawValue)]
            )
            try execute("COMMIT")
            contentRevisionValue &+= 1
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Days whose old `tool` rollups under its own harness may hold another
    /// source's usage, and so must not be replaced by a rebuild from the
    /// tool's logs alone.
    ///
    /// Only Grok has such a past, and it is bounded. Cursor's dashboard
    /// events were ledgered under `tool = 'grok'` by one development build
    /// alone (v1.3.0-dev.30, 2026-08-17; dev.31 the same evening moved them
    /// to `cursor` with `migrateCursorToolRows`), and whatever of them that
    /// build folded into rollups stayed under `grok` — with Grok Build's
    /// harness, since the harness dimension came a day later. A build folds
    /// only days past its 30-day detail window, so such rows can only sit on
    /// days up to `cursorUnderGrokLastFoldedDay` (which leaves two weeks for
    /// an install that kept running that build). Two signals make a day
    /// ambiguous: a day in that window that holds own-harness Grok rows, and
    /// a day whose own-harness rows name a model Grok Build never reports
    /// (anything not `grok…`). Every later day is Grok Build's alone.
    private func ambiguousRebuildDays(_ tool: ToolType, ownHarnesses: [String]) throws -> Set<String> {
        guard tool == .grok else { return [] }
        let bindings: [Binding] = [.text(tool.rawValue), .text(ownHarnesses[0]), .text(ownHarnesses[1])]
        var days = try dayColumn(
            """
            SELECT DISTINCT day FROM usage_daily_rollups
             WHERE tool = ? AND harness IN (?, ?) AND model NOT LIKE 'grok%'
            """,
            bindings
        )
        days.formUnion(try dayColumn(
            """
            SELECT DISTINCT day FROM usage_daily_rollups
             WHERE tool = ? AND harness IN (?, ?) AND day <= ?
            """,
            bindings + [.text(Self.cursorUnderGrokLastFoldedDay)]
        ))
        return days
    }

    /// The last day a Cursor-under-Grok build could have folded into Grok's
    /// rollups: 2026-08-31 (dev.30 shipped 2026-08-17, plus two weeks for a
    /// late update) less the 30-day detail window. See `ambiguousRebuildDays`.
    static let cursorUnderGrokLastFoldedDay = "2026-08-01"

    private func dayColumn(_ sql: String, _ bindings: [Binding]) throws -> Set<String> {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bindAll(bindings, to: statement)
        var days: Set<String> = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw UsageLedgerError.statement }
            if let day = columnText(statement, 0) { days.insert(day) }
        }
        return days
    }

    // MARK: - Rollup / retention

    /// Fold detail rows older than `detailDays` into `usage_daily_rollups`,
    /// delete them, and advance the per-tool detail floor so a later
    /// re-scan of the same history cannot re-insert them.
    ///
    /// When `retentionDays > 0`, rollup rows (and any straggling detail
    /// rows) older than the retention window are deleted outright, and the
    /// floor advances past the pruned window for the same reason.
    public func rollupAndPrune(
        now: Date = Date(),
        detailDays: Int = UsageEventLedger.defaultDetailDays,
        retentionDays: Int
    ) throws {
        try backfillGrokCLI()
        let today = calendar.startOfDay(for: now)
        let detailFrom = calendar.date(byAdding: .day, value: -max(0, detailDays), to: today) ?? today
        let rollupCutoffDay = dayString(for: detailFrom)
        var floorTarget = dayString(
            for: calendar.date(byAdding: .day, value: -1, to: detailFrom) ?? detailFrom
        )

        let normalizedRetention = CostDataSettings.normalizedRetentionDays(retentionDays)
        var retentionDay: String?
        if normalizedRetention > 0 {
            let start = calendar.date(
                byAdding: .day, value: -(normalizedRetention - 1), to: today
            ) ?? today
            retentionDay = dayString(for: start)
            let dayBefore = dayString(
                for: calendar.date(byAdding: .day, value: -1, to: start) ?? start
            )
            if dayBefore > floorTarget { floorTarget = dayBefore }
        }

        try execute("BEGIN IMMEDIATE")
        do {
            // A tool whose rollups are being rebuilt keeps its detail rows
            // and its floor until the rebuild finishes; see
            // `finishRollupRebuildIfPending`.
            try recordAntigravityFolds(before: rollupCutoffDay)
            let scope = "day < ? AND tool NOT IN \(Self.rebuildingToolsSQL)"
            try run(Self.rollupSQL(scope), [.text(rollupCutoffDay)])
            try run("INSERT OR IGNORE INTO ledger_meta(key, value) VALUES('grok_share_floor', ?)",
                    [.text(try detailFloorDay(for: .grok) ?? "")])
            try run(Self.sourceShareFoldSQL(scope), [.text(rollupCutoffDay)])
            try run(
                "DELETE FROM usage_events WHERE day < ? AND tool NOT IN \(Self.rebuildingToolsSQL)",
                [.text(rollupCutoffDay)]
            )
            if let retentionDay {
                try run("DELETE FROM cursor_cloud_ids WHERE day < ?", [.text(retentionDay)])
                try run("DELETE FROM grok_cli_turns WHERE day < ?", [.text(retentionDay)])
                try run("DELETE FROM grok_rebuild_turns WHERE day < ?", [.text(retentionDay)])
                try run("DELETE FROM grok_desktop_receipts WHERE day < ?", [.text(retentionDay)])
                try run("DELETE FROM antigravity_legacy_files WHERE last_day < ?", [.text(retentionDay)])
                // Every table that holds a day's usage — the per-source
                // shares and a pending rebuild's staging included — loses
                // the days past retention together.
                for table in [
                    "usage_daily_rollups", "usage_events", "usage_source_rollups",
                    "usage_rollup_rebuild", "usage_rollup_rebuild_days", "antigravity_folded", "antigravity_legacy_days", "antigravity_replay"
                ] {
                    try run("DELETE FROM \(table) WHERE day < ?", [.text(retentionDay)])
                }
            }
            // Only tools that have actually been ingested get a floor. A
            // provider whose first scan lands after this call must still be
            // allowed to backfill its own history.
            for tool in try ingestedTools() {
                if try isRollupRebuildPending(tool) { continue }
                try advanceFloor(Self.floorKeyPrefix + tool.rawValue, to: floorTarget)
            }
            // The fetch window can reach arbitrarily far back even on a
            // first import or after the last cloud share was displaced.
            try advanceFloor(CursorCloud.floorKey, to: floorTarget)
            try execute("COMMIT")
            // Rows moved between the two tables and retention may have
            // dropped the oldest day outright: `earliestUsageDate`, the model
            // picker and the token headlines can all have changed without a
            // single new event arriving.
            contentRevisionValue &+= 1
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// A row that is not a failed request. Failed requests carry no tokens
    /// and no bill; they live in the detail rows only and are left out of
    /// every total, rollup and request count except their own.
    static let succeededOrUnknownSQL = "(status IS NULL OR status <> 'failed')"

    /// The tools with a pending rollup rebuild, as a subquery.
    private static let rebuildingToolsSQL = """
        (SELECT substr(key, \(rollupRebuildPendingPrefix.count + 1)) FROM ledger_meta
          WHERE key LIKE '\(rollupRebuildPendingPrefix)%')
        """

    /// Failed requests fold into the day's `failed` count only: they are no
    /// request, token or cost of the day (a day of failures alone is a row
    /// with `requests = 0`).
    private static func rollupSQL(_ scope: String) -> String {
        """
        INSERT INTO usage_daily_rollups(
               day, tool, harness, model, requests, fresh_input, output,
               cache_read, cache_creation, cost_micros, unpriced, failed, cache_creation_1h
           )
           SELECT day, tool, COALESCE(harness, \(defaultHarnessCaseSQL())), model,
                  SUM(CASE WHEN \(succeededOrUnknownSQL) THEN 1 ELSE 0 END),
                  COALESCE(SUM(fresh_input), 0), COALESCE(SUM(output), 0),
                  COALESCE(SUM(cache_read), 0), COALESCE(SUM(cache_creation), 0),
                  COALESCE(SUM(cost_micros), 0),
                  SUM(CASE WHEN cost_micros IS NULL AND \(succeededOrUnknownSQL) THEN 1 ELSE 0 END),
                  SUM(CASE WHEN \(succeededOrUnknownSQL) THEN 0 ELSE 1 END),
                  COALESCE(SUM(MIN(COALESCE(cache_creation_1h, 0), cache_creation)), 0)
             FROM usage_events
            WHERE \(scope)
            GROUP BY day, tool, COALESCE(harness, \(defaultHarnessCaseSQL())), model
           ON CONFLICT(day, tool, harness, model) DO UPDATE SET
               requests = usage_daily_rollups.requests + excluded.requests,
               fresh_input = usage_daily_rollups.fresh_input + excluded.fresh_input,
               output = usage_daily_rollups.output + excluded.output,
               cache_read = usage_daily_rollups.cache_read + excluded.cache_read,
               cache_creation = usage_daily_rollups.cache_creation + excluded.cache_creation,
               cost_micros = usage_daily_rollups.cost_micros + excluded.cost_micros,
               unpriced = usage_daily_rollups.unpriced + excluded.unpriced,
               failed = usage_daily_rollups.failed + excluded.failed,
               cache_creation_1h = usage_daily_rollups.cache_creation_1h + excluded.cache_creation_1h
        """
    }

    /// Wipe every ingested row. The schema (and its version stamp) stays so
    /// the next scan can start writing immediately.
    public func eraseAll() throws {
        try eraseAll(privacyOperation: nil)
    }

    func eraseAll(privacyOperation: GrokDesktopHook.PrivacyCleanup?) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("DELETE FROM usage_events")
            try execute("DELETE FROM usage_daily_rollups")
            try execute("DELETE FROM ingested_files")
            try execute("DELETE FROM cursor_cloud_ids")
            try execute("DELETE FROM grok_desktop_receipts")
            try execute("DELETE FROM grok_cli_turns")
            try execute("DELETE FROM grok_rebuild_turns")
            try execute("DELETE FROM antigravity_folded")
            try execute("DELETE FROM antigravity_replay")
            try execute("DELETE FROM antigravity_legacy_files")
            try execute("DELETE FROM antigravity_legacy_days")
            try execute("DELETE FROM usage_rollup_rebuild")
            try execute("DELETE FROM usage_rollup_rebuild_days")
            try execute("DELETE FROM usage_source_rollups")
            try run("DELETE FROM ledger_meta WHERE key <> ?", [.text(Self.schemaVersionKey)])
            try GrokDesktopHook.withPrivacyCleanup(privacyOperation) { try execute("COMMIT") }
            cloudGeneration &+= 1
            completedCapacityScans.removeAll()
            incompleteCapacityScans.removeAll()
            contentRevisionValue &+= 1
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Refresh persisted costs from the active pricing table.
    ///
    /// File mtime/size fingerprints are intentionally blind to price changes.
    /// Repricing in place preserves history whose source file has since been
    /// rotated or removed. Every detail row retains enough request context to
    /// be recalculated. A fully unpriced daily rollup is recovered only when
    /// the active model has linear, tier-independent pricing; ambiguous and
    /// already-priced rollups stay untouched because their request boundaries
    /// are no longer available.
    ///
    /// Chunked and `async` on purpose. This used to read every detail row
    /// into memory and then update them one at a time inside a single
    /// transaction: at 245 000 rows that is a quarter-million `RepricingRow`
    /// values held at once and one write transaction that no other ledger
    /// query can get past. It now walks the table by ascending `id` in
    /// bounded runs, commits each run, and yields between them, so a pricing
    /// refresh interleaves with the Workbench's reads instead of blocking
    /// them. A run that is interrupted leaves the revision marker unwritten,
    /// so the next launch simply reprices again — the calculation is
    /// idempotent against the same price table.
    @discardableResult
    public func prepareForPricingRevision(_ revision: String) async throws -> Bool {
        try await repriceForPricingRevision(revision) != nil
    }

    /// `prepareForPricingRevision`, reporting what moved: one entry per
    /// (tool, day, model) whose summed cost changed, in USD (negative when a
    /// price fell). `nil` when the ledger was already on `revision`.
    ///
    /// `CostHistoryStore` max-merges its daily totals, so a fresh scan at a
    /// lower price can never lower a day it already holds; these deltas are
    /// how a price correction reaches those stored days.
    public func repriceForPricingRevision(
        _ revision: String
    ) async throws -> [PricingRevisionCostChange]? {
        guard !repricingForSync else { return nil }
        repricingForSync = true
        defer { repricingForSync = false }
        // A migration may forget the last revision so every row is priced
        // again under new rules; it has to run before the revision is read.
        try runReingestMigrationsIfNeeded()
        let stored = try scalarText(
            "SELECT value FROM ledger_meta WHERE key = ?",
            [.text(Self.pricingRevisionKey)]
        )
        guard stored != revision else { return nil }

        var deltas: [CostChangeKey: Int64] = [:]
        var desktopDeltas: [CostChangeKey: Int64] = [:]
        func record(_ row: RepricingRow, from old: Int64?, to new: Int64?) {
            let change = (new ?? 0) - (old ?? 0)
            guard change != 0 else { return }
            let key = CostChangeKey(tool: row.tool, day: row.day, model: row.model)
            deltas[key, default: 0] += change
            if row.tool == .grok, row.sourceKey?.hasPrefix("grok-desktop-v1-") == true {
                desktopDeltas[key, default: 0] += change
            }
        }

        var lastID: Int64 = 0
        while true {
            let chunk = try detailRows(after: lastID, limit: Self.repricingChunkSize)
            guard let last = chunk.last else { break }
            lastID = last.id
            try execute("BEGIN IMMEDIATE")
            do {
                for row in chunk {
                    // Cursor dashboard cents are authoritative provider facts,
                    // not estimates from our price table. Source provenance
                    // keeps repricing from overwriting them with catalog rates.
                    if row.sourceKey?.hasPrefix("cursor-event-v1") == true { continue }
                    // A cost the harness reported (Grok's `costUsdTicks`) is
                    // the bill itself; no price table revises it.
                    if row.costSource == Self.reportedCostSource { continue }
                    if row.status == UsageRequestStatus.failed.rawValue { continue }
                    let micros = costMicros(for: row)
                    record(row, from: row.costMicros, to: micros)
                    let costBinding: Binding = if let micros {
                        .integer(micros)
                    } else {
                        .null
                    }
                    try run(
                        "UPDATE usage_events SET cost_micros = ? WHERE id = ?",
                        [costBinding, .integer(row.id)]
                    )
                }
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
            await Task.yield()
        }

        let rollups = try fullyUnpricedRollupRows()
        let shares = try fullyUnpricedSourceShares()
        try execute("BEGIN IMMEDIATE")
        do {
            // A day folded from sources that still change (Mistral Vibe)
            // carries each source's share beside it; pricing a share moves
            // its rollup by the same amount, so the share a later re-read
            // subtracts is the one the rollup holds.
            for share in shares {
                guard CostUsagePricing.canRepriceAggregate(tool: share.row.tool, model: share.row.model),
                      let micros = costMicros(for: share.row)
                else { continue }
                record(share.row, from: nil, to: micros)
                try run(
                    """
                    UPDATE usage_source_rollups SET cost_micros = ?, unpriced = 0
                     WHERE tool = ? AND source_key = ? AND day = ? AND harness = ? AND model = ?
                    """,
                    [
                        .integer(micros), .text(share.row.tool.rawValue), .text(share.source),
                        .text(share.row.day), .text(share.row.harness ?? ""), .text(share.row.model)
                    ]
                )
                try run(
                    """
                    UPDATE usage_daily_rollups
                       SET cost_micros = cost_micros + ?, unpriced = MAX(0, unpriced - ?)
                     WHERE tool = ? AND day = ? AND harness = ? AND model = ?
                    """,
                    [
                        .integer(micros), .integer(share.unpriced), .text(share.row.tool.rawValue),
                        .text(share.row.day), .text(share.row.harness ?? ""), .text(share.row.model)
                    ]
                )
            }
            for row in rollups {
                guard CostUsagePricing.canRepriceAggregate(tool: row.tool, model: row.model) else {
                    continue
                }
                guard let micros = costMicros(for: row) else { continue }
                record(row, from: nil, to: micros)
                // `harness` is part of the rollup's primary key, so it has to
                // be part of the predicate too: two harnesses can hold fully
                // unpriced rows for the same day/tool/model, and matching on
                // the narrower key would stamp the first row's cost onto both.
                try run(
                    """
                    UPDATE usage_daily_rollups
                       SET cost_micros = ?, unpriced = 0
                     WHERE day = ? AND tool = ? AND harness = ? AND model = ?
                       AND unpriced = requests
                    """,
                    [
                        .integer(micros), .text(row.day),
                        .text(row.tool.rawValue), .text(row.harness ?? ""),
                        .text(row.model)
                    ]
                )
            }
            try run(
                """
                INSERT INTO ledger_meta(key, value) VALUES(?, ?)
                   ON CONFLICT(key) DO UPDATE SET value = excluded.value
                """,
                [.text(Self.pricingRevisionKey), .text(revision)]
            )
            try execute("COMMIT")
            // Costs moved even though no row was added or removed, so every
            // revision-keyed cache above this has to see a new number.
            contentRevisionValue &+= 1
            return deltas
                .map { key, micros in
                    PricingRevisionCostChange(
                        tool: key.tool, day: key.day, model: key.model,
                        deltaUSD: Double(micros) / 1_000_000,
                        grokDesktopDeltaUSD: Double(desktopDeltas[key, default: 0]) / 1_000_000
                    )
                }
                .sorted { ($0.tool.rawValue, $0.day, $0.model) < ($1.tool.rawValue, $1.day, $1.model) }
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Detail rows per repricing transaction. Small enough that the write
    /// lock is held for milliseconds, large enough that a 245k-row ledger is
    /// under a hundred transactions.
    private static let repricingChunkSize = 5_000

    private struct CostChangeKey: Hashable {
        let tool: ToolType
        let day: String
        let model: String
    }

    private struct RepricingRow {
        let id: Int64
        let day: String
        let tool: ToolType
        /// Raw stored harness. `nil` on detail rows, which are updated by
        /// `id`; rollup rows always carry one because it is part of their
        /// primary key (`''` is the pre-dimension sentinel).
        let harness: String?
        let model: String
        let freshInput: Int64
        let output: Int64
        let cacheRead: Int64
        let cacheCreation: Int64
        let serviceTier: String?
        let sourceKey: String?
        /// `cost_source`; `reported` rows are never repriced.
        var costSource: String? = nil
        /// The one-hour part of `cacheCreation`, when the row has the split.
        var cacheCreation1h: Int64? = nil
        /// `status`; a failed request is never repriced.
        var status: String? = nil
        /// Stored cost before repricing; `nil` when unpriced. Rollup rows
        /// are only read when fully unpriced, so theirs is always `nil`.
        let costMicros: Int64?
    }

    /// One bounded run of detail rows, keyset-paged by `id` so a chunk can
    /// never overlap or skip a row the previous chunk already repriced.
    private func detailRows(after lastID: Int64, limit: Int) throws -> [RepricingRow] {
        let statement = try prepare(
            """
            SELECT id, day, tool, model, fresh_input, output,
                   cache_read, cache_creation, service_tier, source_key, cost_micros, cost_source,
                   cache_creation_1h, status
              FROM usage_events WHERE id > ? ORDER BY id LIMIT ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bindAll([.integer(lastID), .integer(Int64(limit))], to: statement)
        var rows: [RepricingRow] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let day = columnText(statement, 1),
                  let rawTool = columnText(statement, 2),
                  let tool = ToolType(rawValue: rawTool),
                  let model = columnText(statement, 3)
            else { continue }
            rows.append(RepricingRow(
                id: sqlite3_column_int64(statement, 0),
                day: day,
                tool: tool,
                harness: nil,
                model: model,
                freshInput: sqlite3_column_int64(statement, 4),
                output: sqlite3_column_int64(statement, 5),
                cacheRead: sqlite3_column_int64(statement, 6),
                cacheCreation: sqlite3_column_int64(statement, 7),
                serviceTier: columnText(statement, 8),
                sourceKey: columnText(statement, 9),
                costSource: columnText(statement, 11),
                cacheCreation1h: sqlite3_column_type(statement, 12) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(statement, 12),
                status: columnText(statement, 13),
                costMicros: sqlite3_column_type(statement, 10) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(statement, 10)
            ))
        }
        return rows
    }

    /// Folded source shares (`usage_source_rollups`) priced at nothing yet.
    private func fullyUnpricedSourceShares() throws -> [(row: RepricingRow, source: String, unpriced: Int64)] {
        let statement = try prepare(
            """
            SELECT day, tool, harness, model, fresh_input, output, cache_read, cache_creation,
                   source_key, unpriced
              FROM usage_source_rollups WHERE unpriced > 0 AND unpriced = requests
            """
        )
        defer { sqlite3_finalize(statement) }
        var shares: [(row: RepricingRow, source: String, unpriced: Int64)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let day = columnText(statement, 0),
                  let rawTool = columnText(statement, 1),
                  let tool = ToolType(rawValue: rawTool),
                  let model = columnText(statement, 3),
                  let source = columnText(statement, 8)
            else { continue }
            shares.append((
                row: RepricingRow(
                    id: 0, day: day, tool: tool, harness: columnText(statement, 2) ?? "", model: model,
                    freshInput: sqlite3_column_int64(statement, 4),
                    output: sqlite3_column_int64(statement, 5),
                    cacheRead: sqlite3_column_int64(statement, 6),
                    cacheCreation: sqlite3_column_int64(statement, 7),
                    serviceTier: nil, sourceKey: source, costMicros: nil
                ),
                source: source,
                unpriced: sqlite3_column_int64(statement, 9)
            ))
        }
        return shares
    }

    private func fullyUnpricedRollupRows() throws -> [RepricingRow] {
        let statement = try prepare(
            """
            SELECT day, tool, harness, model, fresh_input, output,
                   cache_read, cache_creation, cache_creation_1h
              FROM usage_daily_rollups r
             WHERE unpriced > 0 AND unpriced = requests
               AND NOT EXISTS(
                   SELECT 1 FROM usage_source_rollups s
                    WHERE s.tool = r.tool AND s.day = r.day AND s.harness = r.harness AND s.model = r.model
               )
            """
        )
        defer { sqlite3_finalize(statement) }
        var rows: [RepricingRow] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let day = columnText(statement, 0),
                  let rawTool = columnText(statement, 1),
                  let tool = ToolType(rawValue: rawTool),
                  let model = columnText(statement, 3)
            else { continue }
            rows.append(RepricingRow(
                id: 0,
                day: day,
                tool: tool,
                harness: columnText(statement, 2) ?? "",
                model: model,
                freshInput: sqlite3_column_int64(statement, 4),
                output: sqlite3_column_int64(statement, 5),
                cacheRead: sqlite3_column_int64(statement, 6),
                cacheCreation: sqlite3_column_int64(statement, 7),
                serviceTier: nil,
                sourceKey: nil,
                cacheCreation1h: sqlite3_column_int64(statement, 8),
                costMicros: nil
            ))
        }
        return rows
    }

    private func costMicros(for row: RepricingRow) -> Int64? {
        Self.syncCostMicros(tool: row.tool, model: row.model, freshInput: row.freshInput,
                            output: row.output, cacheRead: row.cacheRead, cacheCreation: row.cacheCreation,
                            cacheCreation1h: row.cacheCreation1h ?? 0, serviceTier: row.serviceTier)
    }

    static func syncCostMicros(tool: ToolType, model: String, freshInput rawFreshInput: Int64,
                               output rawOutput: Int64, cacheRead rawCacheRead: Int64,
                               cacheCreation rawCacheCreation: Int64, cacheCreation1h: Int64,
                               serviceTier: String?) -> Int64? {
        guard rawFreshInput >= 0, rawOutput >= 0,
              rawCacheRead >= 0, rawCacheCreation >= 0,
              let freshInput = Int(exactly: rawFreshInput),
              let output = Int(exactly: rawOutput),
              let cacheRead = Int(exactly: rawCacheRead),
              let cacheCreation = Int(exactly: rawCacheCreation)
        else { return nil }
        let inputSum = freshInput.addingReportingOverflow(cacheRead)
        guard !inputSum.overflow else { return nil }
        let inputWithCache = inputSum.partialValue

        let isFast = serviceTier == "fast" || serviceTier == "priority"
        let cost: Double? = switch tool {
        case .codex:
            CostUsagePricing.codexCostUSD(
                model: model,
                inputTokens: inputWithCache,
                cachedInputTokens: cacheRead,
                outputTokens: output,
                serviceTier: serviceTier
            )
        case .claude:
            CostUsagePricing.claudeCostUSD(
                model: model,
                inputTokens: freshInput,
                cacheReadInputTokens: cacheRead,
                cacheCreationInputTokens: cacheCreation,
                outputTokens: output,
                isFast: isFast,
                cacheCreation1hInputTokens: Int(clamping: cacheCreation1h)
            )
        case .gemini:
            CostUsagePricing.geminiCostUSD(
                model: model,
                inputTokens: inputWithCache,
                cacheReadInputTokens: cacheRead,
                outputTokens: output
            )
        case .grok:
            // Cache writes are uncached input; only reads take the cached rate.
            CostUsagePricing.grokCostUSD(
                model: model,
                inputTokens: inputWithCache + cacheCreation,
                cachedInputTokens: cacheRead,
                outputTokens: output, aggregate: serviceTier == "turn-aggregate"
            )
        case .antigravity:
            CostUsagePricing.antigravityCostUSD(
                model: model,
                inputTokens: freshInput,
                cacheReadInputTokens: cacheRead,
                cacheCreationInputTokens: cacheCreation,
                outputTokens: output
            )
        case .muse:
            CostUsagePricing.museCostUSD(
                model: model,
                inputTokens: inputWithCache,
                cachedInputTokens: cacheRead,
                outputTokens: output
            )
        case .mistralVibe:
            CostUsagePricing.mistralCostUSD(
                model: model,
                inputTokens: inputWithCache,
                cachedInputTokens: cacheRead,
                outputTokens: output
            )
        case .devin:
            CostUsagePricing.devinCostUSD(
                model: model,
                inputTokens: freshInput,
                cacheTokens: cacheRead + cacheCreation,
                cacheCreationTokens: cacheCreation,
                outputTokens: output
            )
        case .noQuotaHarness:
            CostUsagePricing.noQuotaHarnessCostUSD(
                model: model,
                inputTokens: freshInput,
                cacheReadTokens: cacheRead,
                cacheWriteTokens: cacheCreation,
                outputTokens: output
            )
        case .chatgptChat, .museAgent, .alibaba, .alibabaTokenPlan, .copilot, .zai, .minimax, .kimi,
             .cursor, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan,
             .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass,
             .kilo, .kiro, .ollama, .openRouter, .deepSeek, .typeSafe, .warp:
            nil
        }
        return cost.flatMap(PricedUsageEvent.micros(fromUSD:))
    }

    private func advanceFloor(_ key: String, to day: String) throws {
        try run("""
            INSERT INTO ledger_meta(key, value) VALUES(?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value WHERE value < excluded.value
            """, [.text(key), .text(day)])
    }

    /// Last folded day for local files of `tool`, or nil when
    /// nothing has been rolled up yet.
    public func detailFloorDay(for tool: ToolType) throws -> String? {
        try scalarText(
            "SELECT value FROM ledger_meta WHERE key = ?",
            [.text(Self.floorKeyPrefix + tool.rawValue)]
        )
    }

    func syncSourceStates() -> [Harness: SyncDeviceSourceState] {
        let witnessed = try? availableLocalSyncHarnesses()
        return Dictionary(uniqueKeysWithValues: Harness.allCases.map { harness in
            if harness == .cursor || harness == .grokBot { return (harness, .unsupported) }
            guard let witnessed else { return (harness, .error) }
            return (harness, witnessed.contains(harness) ? .ok : .absent)
        })
    }

    private func availableLocalSyncHarnesses() throws -> Set<Harness> {
        let query = try prepare("""
            SELECT DISTINCT harness FROM usage_events WHERE 1 \(Self.excludeCloud)
            UNION SELECT DISTINCT harness FROM usage_daily_rollups WHERE 1 \(Self.excludeCloud)
            """)
        defer { sqlite3_finalize(query) }
        var result: Set<Harness> = []
        while sqlite3_step(query) == SQLITE_ROW {
            if let raw = columnText(query, 0), let harness = Harness(rawValue: raw) { result.insert(harness) }
        }
        return result
    }

    func syncDetailFloors() throws -> [ToolType: Date] {
        var floors: [ToolType: Date] = [:]
        for tool in ToolType.allCases {
            if let day = try detailFloorDay(for: tool), let date = dayFormatter.date(from: day) {
                floors[tool] = calendar.date(byAdding: .day, value: 1, to: date)
            }
        }
        return floors
    }

    private func ingestedTools() throws -> [ToolType] {
        let statement = try prepare("SELECT DISTINCT tool FROM ingested_files")
        defer { sqlite3_finalize(statement) }
        var tools: [ToolType] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let raw = columnText(statement, 0), let tool = ToolType(rawValue: raw) {
                tools.append(tool)
            }
        }
        return tools
    }

#if DEBUG
    func debugSetSyncPricingInProgress(_ inProgress: Bool) { repricingForSync = inProgress }
#endif

    func syncPricingState() throws -> (ready: Bool, revision: String?) {
        (ready: !repricingForSync, revision: try scalarText(
            "SELECT value FROM ledger_meta WHERE key = ?", [.text(Self.pricingRevisionKey)]))
    }

    func syncDayLabels(_ seconds: [Int64]) -> [String] {
        seconds.map { dayString(for: Date(timeIntervalSince1970: Double($0))) }
    }

    /// Daily evidence whose original event identities are unavailable.
    /// Events outside the wire retention window have the same granularity.
    func syncLegacyDays(before retention: Int64, fallback: [CostHistoryStore.SyncDay],
                        hours: [Int64: Int64]) throws -> [SyncMutation] {
        let legacyRevision = try scalarText("SELECT CAST(revision AS TEXT) FROM temp.sync_legacy_revision", []).flatMap(Int64.init) ?? 0
        // A raw event may claim a civil day previously supplied only by
        // snapshot history. Include the adjacent UTC day of that boundary.
        let lastFallback = fallback.map(\.day).max().flatMap(dayFormatter.date(from:))
        let cutoff = max(retention, lastFallback.map { Int64($0.timeIntervalSince1970) + 2 * 86_400 } ?? retention)
        let historicalHours = hours.filter { $0.key < cutoff }
        if let cached = legacyPublication, cached.revision == legacyRevision, cached.retention == retention,
           cached.hours == historicalHours, cached.fallback == fallback { return cached.records }
        let sql = """
            SELECT day,harness,model,requests,fresh_input,output,cache_read,cache_creation,
                   cache_creation_1h,cost_micros,unpriced,failed
              FROM usage_daily_rollups WHERE tool!='cursor' AND harness NOT IN ('cursor','grokBot')
             UNION ALL
            SELECT day,COALESCE(harness, \(Self.defaultHarnessCaseSQL())),model,
                   SUM(\(Self.succeededOrUnknownSQL)),SUM(fresh_input),SUM(output),
                   SUM(cache_read),SUM(cache_creation),SUM(COALESCE(cache_creation_1h,0)),
                   COALESCE(SUM(cost_micros),0),
                   SUM(cost_micros IS NULL AND \(Self.succeededOrUnknownSQL)),
                   SUM(NOT \(Self.succeededOrUnknownSQL))
              FROM usage_events WHERE ts<? AND tool!='cursor'
               AND COALESCE(harness, '') NOT IN ('cursor','grokBot')
             GROUP BY day,tool,harness,model
            """
        var days: [String: [String: [Int64]]] = [:]
        try forEachDashboardRow(sql, [.integer(retention)]) { row in
            guard let day = columnText(row, 0), let harness = columnText(row, 1),
                  Harness(rawValue: harness) != nil, let model = columnText(row, 2),
                  SyncUsage.validDay(day) else { return }
            let id = "legacy/\(harness)/\(day)"
            let key = SyncUsage.validModel(model) ? model : "unknown"
            var metrics = days[id]?[key] ?? Array(repeating: 0, count: SyncUsage.legacyMetrics.count)
            for index in metrics.indices {
                metrics[index] += sqlite3_column_int64(row, Int32(index + 3))
            }
            days[id, default: [:]][key] = metrics
        }
        var toolTotals: Set<String> = []
        if !fallback.isEmpty {
            var represented: [ToolType: Set<String>] = [:]
            try forEachDashboardRow("""
                SELECT DISTINCT tool,day FROM usage_daily_rollups WHERE 1 \(Self.excludeCloud)
                UNION SELECT DISTINCT tool,day FROM usage_events WHERE 1 \(Self.excludeCloud)
                """, []) { row in
                if let tool = columnText(row, 0).flatMap(ToolType.init(rawValue:)), let day = columnText(row, 1) {
                    represented[tool, default: []].insert(day)
                }
            }
            for row in fallback where represented[row.tool]?.contains(row.day) != true {
                guard let harness = Harness.defaultHarness(for: row.tool), SyncUsage.validDay(row.day) else { continue }
                let id = "legacy/\(harness.rawValue)/\(row.day)"
                days[id] = ["unknown": [0, row.tokens, 0, 0, 0, 0, row.micros, 0, 0]]
                toolTotals.insert(id)
            }
        }
        let records = days.keys.sorted().map { id in
            let parts = id.split(separator: "/")
            return SyncUsage.legacyMutation(id: id, harness: String(parts[1]), day: String(parts[2]),
                                            models: days[id]!, toolTotal: toolTotals.contains(id))
        }
        legacyPublication = (legacyRevision, retention, historicalHours, fallback, records)
        return records
    }

    /// SQLite's localtime modifier uses the process zone captured by SQLite.
    /// This cache uses the ledger's viewer calendar, including DST boundaries.
    private final class ViewerDay {
        let calendar: Calendar
        let formatter: DateFormatter
        var day: DateInterval?
        var label = ""

        init(calendar: Calendar, formatter: DateFormatter) {
            self.calendar = calendar
            self.formatter = formatter
        }

        static func install(on database: OpaquePointer, calendar: Calendar, formatter: DateFormatter) throws {
            let state = Unmanaged.passRetained(ViewerDay(calendar: calendar, formatter: formatter))
            let result = sqlite3_create_function_v2(database, "viewer_day", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC,
                state.toOpaque(), { context, _, args in
                    guard let context, let pointer = sqlite3_user_data(context), let args else { return }
                    let state = Unmanaged<ViewerDay>.fromOpaque(pointer).takeUnretainedValue()
                    let date = Date(timeIntervalSince1970: Double(sqlite3_value_int64(args[0])))
                    if state.day.map({ date >= $0.start && date < $0.end }) != true {
                        state.day = state.calendar.dateInterval(of: .day, for: date)
                        state.label = state.formatter.string(from: date)
                    }
                    sqlite3_result_text(context, state.label, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }, nil, nil, { pointer in
                    if let pointer { Unmanaged<ViewerDay>.fromOpaque(pointer).release() }
                })
            guard result == SQLITE_OK else { throw UsageLedgerError.statement }
        }
    }

    // MARK: - Queries

    /// Headline totals over `filter`, stitched across the detail/rollup
    /// boundary: request-level rows contribute for the days above each
    /// tool's floor, daily rollups contribute for the whole days below it.
    public func summary(_ filter: UsageQueryFilter) async throws -> UsageSummaryMetrics {
        let preparedAdoption = try await prepareSelection(filter.devices)
        var requests = 0
        var unpriced = 0
        var priced = 0
        var freshInput: Int64 = 0
        var output: Int64 = 0
        var cacheRead: Int64 = 0
        var cacheCreation: Int64 = 0
        var cost: Int64 = 0

        let detail = detailPredicate(filter)
        let detailStatement = try prepare(
            """
            SELECT COUNT(*), COALESCE(SUM(fresh_input), 0), COALESCE(SUM(output), 0),
                   COALESCE(SUM(cache_read), 0), COALESCE(SUM(cache_creation), 0),
                   COALESCE(SUM(cost_micros), 0),
                   COALESCE(SUM(CASE WHEN cost_micros IS NULL THEN 1 ELSE 0 END), 0)
              FROM \(detailTable(filter.devices)) WHERE \(detail.sql)
            """
        )
        defer { sqlite3_finalize(detailStatement) }
        bindAll(detail.bindings, to: detailStatement)
        if sqlite3_step(detailStatement) == SQLITE_ROW {
            requests += Int(sqlite3_column_int64(detailStatement, 0))
            freshInput += sqlite3_column_int64(detailStatement, 1)
            output += sqlite3_column_int64(detailStatement, 2)
            cacheRead += sqlite3_column_int64(detailStatement, 3)
            cacheCreation += sqlite3_column_int64(detailStatement, 4)
            cost += sqlite3_column_int64(detailStatement, 5)
            let detailUnpriced = Int(sqlite3_column_int64(detailStatement, 6))
            unpriced += detailUnpriced
            priced += Int(sqlite3_column_int64(detailStatement, 0)) - detailUnpriced
        }

        if let rollup = rollupPredicate(filter) {
            let statement = try prepare(
                """
                SELECT COALESCE(SUM(requests), 0), COALESCE(SUM(fresh_input), 0),
                       COALESCE(SUM(output), 0), COALESCE(SUM(cache_read), 0),
                       COALESCE(SUM(cache_creation), 0), COALESCE(SUM(cost_micros), 0),
                       COALESCE(SUM(unpriced), 0)
                  FROM \(rollupTable(filter.devices)) WHERE \(rollup.sql)
                """
            )
            defer { sqlite3_finalize(statement) }
            bindAll(rollup.bindings, to: statement)
            if sqlite3_step(statement) == SQLITE_ROW {
                let rollupRequests = Int(sqlite3_column_int64(statement, 0))
                let rollupUnpriced = Int(sqlite3_column_int64(statement, 6))
                requests += rollupRequests
                freshInput += sqlite3_column_int64(statement, 1)
                output += sqlite3_column_int64(statement, 2)
                cacheRead += sqlite3_column_int64(statement, 3)
                cacheCreation += sqlite3_column_int64(statement, 4)
                cost += sqlite3_column_int64(statement, 5)
                unpriced += rollupUnpriced
                priced += rollupRequests - rollupUnpriced
            }
        }

        // Failed requests in range, reported beside the totals and never
        // inside them. A status filter that leaves failed requests out asks
        // for none of them.
        let wantsFailed = filter.statuses.map { $0.contains(.failed) } ?? true
        var failedFilter = filter
        failedFilter.statuses = [.failed]
        let failed = detailPredicate(failedFilter, listing: true)
        let failedStatement = try prepare("SELECT COUNT(*) FROM \(detailTable(filter.devices)) WHERE \(failed.sql)")
        defer { sqlite3_finalize(failedStatement) }
        bindAll(failed.bindings, to: failedStatement)
        var failedRequests = wantsFailed && sqlite3_step(failedStatement) == SQLITE_ROW
            ? Int(sqlite3_column_int64(failedStatement, 0)) : 0
        // Days already folded keep their failed requests as a count.
        var foldedFilter = filter
        foldedFilter.statuses = nil
        if wantsFailed, let folded = rollupPredicate(foldedFilter, keepingFailedOnlyDays: true) {
            let statement = try prepare("SELECT COALESCE(SUM(failed), 0) FROM \(rollupTable(filter.devices)) WHERE \(folded.sql)")
            defer { sqlite3_finalize(statement) }
            bindAll(folded.bindings, to: statement)
            if sqlite3_step(statement) == SQLITE_ROW {
                failedRequests += Int(sqlite3_column_int64(statement, 0))
            }
        }

        if let authoritative = try authorityDays(filter, preparedAdoption) {
            return .init(requests: requests, unpricedRequests: unpriced,
                         costMicros: authoritative.isEmpty ? nil : authoritative.reduce(0) { $0 + $1.micros },
                         freshInput: 0, output: 0, cacheRead: 0, cacheCreation: 0, failedRequests: failedRequests,
                         unattributedTokens: authoritative.reduce(0) { $0 + $1.tokens })
        }

        return UsageSummaryMetrics(
            requests: requests,
            unpricedRequests: unpriced,
            costMicros: priced > 0 || cost > 0 ? cost : nil,
            freshInput: freshInput,
            output: output,
            cacheRead: cacheRead,
            cacheCreation: cacheCreation,
            failedRequests: failedRequests
        )
    }

    /// All token headline windows in one pass over per-day aggregates.
    ///
    /// CostSnapshot remains the authority for USD because it preserves
    /// provider corrections and pricing semantics. Token headlines use the
    /// request ledger: it is the source the Workbench and Overview Usage Mix
    /// already expose, and it keeps `PEAK TOK DAY` independent from both the
    /// cost peak and the cost snapshot's source-replacement lifecycle.
    public func tokenHeadlineTotals(
        tools: [ToolType]? = nil,
        now: Date = Date()
    ) throws -> UsageTokenHeadlineTotals {
        if tools?.isEmpty == true {
            return UsageTokenHeadlineTotals(
                allTimeTokens: 0, todayTokens: 0, yesterdayTokens: 0,
                last7DaysTokens: 0, last30DaysTokens: 0,
                peakDayTokens: 0, peakDay: nil
            )
        }
        // Both halves are needed and neither can be dropped: `rollupAndPrune`
        // moves a day's rows from `usage_events` into `usage_daily_rollups`
        // once it is 30 days old, so all-time and peak live in the rollups
        // *and* in the last month of detail. What can be avoided is repeating
        // the pass — the answer only moves when the ledger does, or when the
        // local day turns over.
        let cacheKey = tools.map { $0.map(\.rawValue).joined(separator: ",") } ?? "*"
        let today = calendar.startOfDay(for: now)
        let todayKey = dayString(for: today)
        if headlineCacheRevision != contentRevisionValue || headlineCacheDay != todayKey {
            headlineCacheRevision = contentRevisionValue
            headlineCacheDay = todayKey
            headlineCache.removeAll(keepingCapacity: true)
        }
        if let cached = headlineCache[cacheKey] { return cached }

        let selected = tools.map { Set($0.map(\.rawValue)) }
        var byDay: [Date: Int64] = [:]
        for row in try localTokenDays() where selected?.contains(row.tool) != false {
            if let day = dayFormatter.date(from: row.day) { byDay[day, default: 0] += row.tokens }
        }
        let totals = UsageTokenHeadlineTotals.daily(byDay, today: today, calendar: calendar)
        headlineCache[cacheKey] = totals
        return totals
    }

    /// The exact two tables and token columns behind the standalone headline.
    /// Read only local ledger tables, regardless of the attached workspace.
    private func localTokenDays(forSync: Bool = false) throws -> [LocalTokenDay] {
        if let cache = forSync ? syncTokenDaysCache : localTokenDaysCache, cache.revision == contentRevisionValue { return cache.days }
        var result: [LocalTokenDay] = []
        try forEachDashboardRow("""
            SELECT tool,day,SUM(tokens) FROM (
                SELECT tool,day,SUM(fresh_input+output+cache_read+cache_creation) AS tokens
                  FROM usage_events WHERE 1 \(forSync ? Self.excludeCloud : "") GROUP BY tool,day
                UNION ALL
                SELECT tool,day,SUM(fresh_input+output+cache_read+cache_creation)
                  FROM usage_daily_rollups WHERE 1 \(forSync ? Self.excludeCloud : "") GROUP BY tool,day
            ) GROUP BY tool,day ORDER BY tool,day
            """, []) { row in
            if let tool = columnText(row, 0), let day = columnText(row, 1) {
                result.append(.init(tool: tool, day: day, tokens: sqlite3_column_int64(row, 2)))
            }
        }
        if forSync { syncTokenDaysCache = (contentRevisionValue, result) }
        else { localTokenDaysCache = (contentRevisionValue, result) }
        return result
    }

    func dashboardTokenDays() throws -> [ToolType: [String: Int]] {
        var days: [ToolType: [String: Int]] = [:]
        for row in try localTokenDays() {
            guard let tool = ToolType(rawValue: row.tool), tool == .cursor || tool == .grok else { continue }
            days[tool, default: [:]][row.day] = Int(row.tokens)
        }
        return days
    }

    func dashboardTransfers(forSync: Bool = false) throws -> [GrokDashboardUsage.Transfer] {
        var result: [GrokDashboardUsage.Transfer] = []
        try forEachDashboardRow("""
            SELECT tool,day,date(ts,'unixepoch'),SUM(fresh_input+output+cache_read+cache_creation)
              FROM usage_events
             WHERE tool IN ('grok','cursor') AND day<>date(ts,'unixepoch')
               \(forSync ? Self.excludeCloud : "") AND COALESCE(status,'')!='failed'
             GROUP BY tool,day,date(ts,'unixepoch')
            """, []) { row in
            if let tool = columnText(row, 0).flatMap(ToolType.init(rawValue:)),
               let local = columnText(row, 1), let utc = columnText(row, 2) {
                result.append(.init(tool: tool, local: local, utc: utc, tokens: Int(sqlite3_column_int64(row, 3))))
            }
        }
        return result
    }

    func syncTokenDayRecords(now: Date) throws -> [SyncMutation] {
        let today = calendar.startOfDay(for: now)
        let first = calendar.date(byAdding: .day, value: -(Self.defaultDetailDays - 1), to: today) ?? today
        let cutoff = dayString(for: first)
        let offsets = Dictionary(grouping: try dashboardTransfers(forSync: true).filter { $0.tool == .cursor }, by: \.local)
        return try localTokenDays(forSync: true).compactMap { row in
            guard let tool = ToolType(rawValue: row.tool), SyncUsage.validDay(row.day) else { return nil }
            var day = SyncLedgerTokenDay(tool: tool, day: row.day, tokens: row.tokens)
            if tool == .cursor {
                for transfer in offsets[row.day] ?? [] {
                    let amount = min(row.tokens - day.previousUTC - day.nextUTC, Int64(transfer.tokens))
                    if transfer.utc < row.day { day.previousUTC += amount }
                    else { day.nextUTC += amount }
                }
            }
            return SyncTokenAuthority.record(day, early: row.day < cutoff)
        }
    }

    /// Zero-filled series across the filter's range.
    ///
    /// Hourly buckets read request-level rows only — daily rollups have no
    /// sub-day resolution to give back. An explicitly requested hourly range
    /// can nevertheless cross a tool's detail floor after retention has run,
    /// so resolve it against the floors actually recorded in this ledger. A
    /// day series is preferable to an apparently valid all-zero hourly chart
    /// that disagrees with the summary beside it.
    public func trend(
        _ filter: UsageQueryFilter,
        bucket: UsageTrendBucket? = nil
    ) async throws -> UsageTrendSeries {
        let preparedAdoption = try await prepareSelection(filter.devices)
        let requested = bucket ?? UsageTrendBucket.recommended(for: filter.range)
        let authority = try authorityDays(filter, preparedAdoption)
        let resolved = try authority == nil ? resolvedTrendBucket(for: filter, requested: requested) : (requested == .week ? .week : .day)
        let starts = bucketStarts(for: filter.range, bucket: resolved)
        var totals: [Date: Accumulator] = [:]
        var providerTotals: [ToolType: [Date: Accumulator]] = [:]

        func add(_ statement: OpaquePointer, tool: ToolType, key: Date, offset: Int32) {
            totals[key, default: .zero].add(statement, offset: offset)
            providerTotals[tool, default: [:]][key, default: .zero].add(statement, offset: offset)
        }

        if let authority {
            for row in authority {
                guard let date = dayFormatter.date(from: row.day), let key = bucketStart(for: date, bucket: resolved) else { continue }
                totals[key, default: .zero].unattributed += row.tokens
                totals[key, default: .zero].cost += row.micros
                providerTotals[row.tool, default: [:]][key, default: .zero].unattributed += row.tokens
                providerTotals[row.tool, default: [:]][key, default: .zero].cost += row.micros
            }
        } else { switch resolved {
        case .hour, .sixHours:
            // Both need the per-event detail: a six-hour block is four hours
            // of it, keyed to the block the event's hour falls in.
            let detail = detailPredicate(filter)
            let statement = try prepare(
                """
                SELECT ts, tool, fresh_input, output, cache_read, cache_creation,
                       COALESCE(cost_micros, 0)
                  FROM \(detailTable(filter.devices)) WHERE \(detail.sql)
                """
            )
            defer { sqlite3_finalize(statement) }
            bindAll(detail.bindings, to: statement)
            while sqlite3_step(statement) == SQLITE_ROW {
                let date = Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 0)))
                guard let key = bucketStart(for: date, bucket: resolved),
                      let rawTool = columnText(statement, 1),
                      let tool = ToolType(rawValue: rawTool)
                else { continue }
                add(statement, tool: tool, key: key, offset: 2)
            }
        case .day, .week:
            let detail = detailPredicate(filter)
            let detailStatement = try prepare(
                """
                SELECT day, tool, COALESCE(SUM(fresh_input), 0), COALESCE(SUM(output), 0),
                       COALESCE(SUM(cache_read), 0), COALESCE(SUM(cache_creation), 0),
                       COALESCE(SUM(cost_micros), 0)
                  FROM \(detailTable(filter.devices)) WHERE \(detail.sql) GROUP BY day, tool
                """
            )
            defer { sqlite3_finalize(detailStatement) }
            bindAll(detail.bindings, to: detailStatement)
            while sqlite3_step(detailStatement) == SQLITE_ROW {
                guard let raw = columnText(detailStatement, 0),
                      let day = dayFormatter.date(from: raw),
                      let key = bucketStart(for: day, bucket: resolved),
                      let rawTool = columnText(detailStatement, 1),
                      let tool = ToolType(rawValue: rawTool)
                else { continue }
                add(detailStatement, tool: tool, key: key, offset: 2)
            }
            if let rollup = rollupPredicate(filter) {
                let statement = try prepare(
                    """
                    SELECT day, tool, COALESCE(SUM(fresh_input), 0), COALESCE(SUM(output), 0),
                           COALESCE(SUM(cache_read), 0), COALESCE(SUM(cache_creation), 0),
                           COALESCE(SUM(cost_micros), 0)
                      FROM \(rollupTable(filter.devices)) WHERE \(rollup.sql) GROUP BY day, tool
                    """
                )
                defer { sqlite3_finalize(statement) }
                bindAll(rollup.bindings, to: statement)
                while sqlite3_step(statement) == SQLITE_ROW {
                    guard let raw = columnText(statement, 0),
                          let day = dayFormatter.date(from: raw),
                          let key = bucketStart(for: day, bucket: resolved),
                          let rawTool = columnText(statement, 1),
                          let tool = ToolType(rawValue: rawTool)
                    else { continue }
                    add(statement, tool: tool, key: key, offset: 2)
                }
            }
        } }

        let points = starts.map { start -> UsageTrendPoint in
            let value = totals[start] ?? .zero
            return UsageTrendPoint(
                bucketStart: start,
                freshInput: value.freshInput,
                output: value.output,
                cacheRead: value.cacheRead,
                cacheCreation: value.cacheCreation,
                costMicros: value.cost, unattributedTokens: value.unattributed
            )
        }
        let providers = providerTotals
            .map { tool, values in
                UsageProviderTrendSeries(
                    tool: tool,
                    points: starts.map { start in
                        let value = values[start] ?? .zero
                        return UsageTrendPoint(
                            bucketStart: start,
                            freshInput: value.freshInput,
                            output: value.output,
                            cacheRead: value.cacheRead,
                            cacheCreation: value.cacheCreation,
                            costMicros: value.cost, unattributedTokens: value.unattributed
                        )
                    }
                )
            }
            .sorted { $0.tool.rawValue < $1.tool.rawValue }
        return UsageTrendSeries(bucket: resolved, points: points, providerSeries: providers)
    }

    /// The finest trend bucket this ledger can draw honestly for `filter`.
    ///
    /// A floor is the last local day folded into `usage_daily_rollups`; detail
    /// starts on the following midnight. A range touching that folded day has
    /// no hour-level evidence, even if it has only 24 buckets and even if a
    /// different selected tool has newer detail. Falling back for the whole
    /// series keeps the stacked provider chart and its summary on the same
    /// data contract.
    private func resolvedTrendBucket(
        for filter: UsageQueryFilter,
        requested: UsageTrendBucket
    ) throws -> UsageTrendBucket {
        guard requested == .hour || requested == .sixHours else { return requested }
        if syncAttachment?.published == true, !filter.devices.usesLocalLedger {
            if let rollup = rollupPredicate(filter),
               try scalarText("SELECT day FROM \(rollupTable(filter.devices)) WHERE \(rollup.sql) LIMIT 1", rollup.bindings) != nil {
                return .day
            }
            return requested
        }
        guard includesLocal(filter.devices) else { return .hour }

        // Cloud rows are the exception to Harness.ledgerTool. Check the
        // folded evidence itself so a displaced import cannot veto detail.
        if filter.tools?.contains(CursorCloud.tool) != false,
           filter.harnesses?.contains(CursorCloud.harness) != false,
           let rollup = rollupPredicate(filter, includingPartialDays: true),
           try scalarText("""
               SELECT day FROM usage_daily_rollups WHERE \(CursorCloud.rows) AND \(rollup.sql) LIMIT 1
               """, rollup.bindings) != nil {
            return .day
        }
        let selected = Self.floorCheckTools(
            tools: filter.tools, harnesses: filter.harnesses
        )
        let tools = try selected ?? ingestedTools()
        for tool in tools {
            guard let floor = try detailFloorDay(for: tool),
                  let floorDay = dayFormatter.date(from: floor),
                  let firstDetailDay = calendar.date(byAdding: .day, value: 1, to: floorDay)
            else { continue }
            if filter.range.start < firstDetailDay {
                return .day
            }
        }
        return .hour
    }

    /// Tools whose detail floor may veto an hourly chart for a filter, or
    /// `nil` when the answer is "every tool this ledger has ingested".
    ///
    /// A harness selection narrows the quota-side tool just as surely as a
    /// company chip does — filtering to Claude Code cannot surface a single
    /// Codex row. Ignoring `harnesses` here let an unrelated provider's old
    /// rollups drag a harness-only chart down from hourly to daily. When both
    /// axes are set the filter matches their intersection, so the floor check
    /// does too; an empty intersection matches nothing and vetoes nothing.
    static func floorCheckTools(
        tools: [ToolType]?,
        harnesses: [Harness]?
    ) -> [ToolType]? {
        let fromTools = tools.map(Set.init)
        let fromHarnesses = harnesses.map { Set($0.map(\.ledgerTool)) }
        let selected: Set<ToolType>? = switch (fromTools, fromHarnesses) {
        case let (explicit?, derived?): explicit.intersection(derived)
        case let (explicit?, nil): explicit
        case let (nil, derived?): derived
        case (nil, nil): nil
        }
        // Rebuild in declaration order so the check is deterministic.
        return selected.map { set in ToolType.allCases.filter(set.contains) }
    }

    /// Whether every selected provider still has request-level evidence for
    /// every hour in `filter`. The Workbench uses this to keep the Hourly
    /// picker synchronized with the defensive fallback in `trend`.
    public func supportsHourlyTrend(_ filter: UsageQueryFilter) throws -> Bool {
        try resolvedTrendBucket(for: filter, requested: .hour) == .hour
    }

    /// One page of request-level rows, newest first.
    ///
    /// Request-level rows exist only **above** each tool's detail floor —
    /// older history has been folded into `usage_daily_rollups` and can no
    /// longer be enumerated per request. `totalCount` therefore counts the
    /// detail rows in range, not the summary's request count.
    ///
    /// Pass the previous page's `nextCursor` as `after` to continue; `nil`
    /// starts at the newest row. This is a keyset scan rather than
    /// `LIMIT`/`OFFSET`: the old form made SQLite walk and discard every row
    /// ahead of the page, so page *n* cost *n* times page 0, and an event
    /// ingested between two pages shifted every later offset by one — a row
    /// the caller already had would come back, or one it never saw would be
    /// skipped.
    public func requestPage(
        _ filter: UsageQueryFilter,
        projects: [String]? = nil,
        after cursor: UsageRequestCursor? = nil,
        pageSize: Int,
        includeTotal: Bool = true
    ) throws -> UsageRequestPage {
        // The page this answers is exactly what the harness index and the
        // statistics exist for, so never serve one without them.
        optimizeStorage()
        let size = min(max(1, pageSize), 1_000)
        // The Usage page's project filter; `UsageQueryFilter` predates it.
        // The one query a status filter narrows: the rows it lists.
        let detail = dashboardDetailPredicate(filter, projects: projects, listing: true)

        // COUNT(*) has to visit every matched row, so it costs the same
        // whether it answers for page 0 or page 40 — and it answers the same
        // thing, because the filter a run pages through is pinned. Callers
        // continuing a run pass `includeTotal: false` and keep the number the
        // first page gave them.
        var total: Int?
        if includeTotal {
            let countStatement = try prepare(
                "SELECT COUNT(*) FROM \(detailTable(filter.devices)) WHERE \(detail.sql)"
            )
            defer { sqlite3_finalize(countStatement) }
            bindAll(detail.bindings, to: countStatement)
            total = sqlite3_step(countStatement) == SQLITE_ROW
                ? Int(sqlite3_column_int64(countStatement, 0))
                : 0
        }

        // Row values compare left to right, which is exactly the page's
        // ordering — so this stays a range scan on an index that already
        // sorts by (ts DESC, id DESC) instead of a filter applied after one.
        let keyset = cursor == nil ? "" : " AND (ts, id) < (?, ?)"
        let includesRemote = !selectedPeers(filter.devices).isEmpty
        let attribution = includesRemote ? ", sync_device, sync_project" : ""
        let statement = try prepare(
            """
            SELECT id, tool, ts, model, fresh_input, output, cache_read, cache_creation,
                   cost_micros, service_tier, session_id, source_key, harness,
                   duration_ms, first_token_ms, status\(attribution)
              FROM \(detailTable(filter.devices)) WHERE \(detail.sql)\(keyset)
             ORDER BY ts DESC, id DESC LIMIT ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bindAll(detail.bindings, to: statement)
        var next = Int32(detail.bindings.count)
        if let cursor {
            bind(.integer(cursor.ts), at: next + 1, to: statement)
            bind(.integer(cursor.id), at: next + 2, to: statement)
            next += 2
        }
        bind(.integer(Int64(size)), at: next + 1, to: statement)

        // Timing never leaves this Mac, so the synchronized index has none.
        // While this Mac publishes, its own rows come from that index too
        // (the cross-device winner is decided there) and take their timing
        // back from the local row of the same request: same tool, second,
        // model and token counts. It is looked up for the page's rows only,
        // and a request that matches more than one local row gets none.
        let ownDevice = syncAttachment.flatMap { $0.published ? $0.localDevice : nil }
        let ownTiming = try ownDevice.map { _ in
            try prepare("""
                SELECT COUNT(*), MAX(duration_ms), MAX(first_token_ms) FROM main.usage_events
                 WHERE tool=? AND ts=? AND model=? AND output=? AND fresh_input=? AND cache_read=? AND cache_creation=?
                """)
        }
        defer { if let ownTiming { sqlite3_finalize(ownTiming) } }
        func localTiming(_ row: OpaquePointer, tool: String, model: String) -> (duration: Int64?, first: Int64?) {
            guard let ownTiming else { return (nil, nil) }
            sqlite3_reset(ownTiming)
            bind(.text(tool), at: 1, to: ownTiming)
            bind(.integer(sqlite3_column_int64(row, 2)), at: 2, to: ownTiming)
            bind(.text(model), at: 3, to: ownTiming)
            bind(.integer(sqlite3_column_int64(row, 5)), at: 4, to: ownTiming)
            bind(.integer(sqlite3_column_int64(row, 4)), at: 5, to: ownTiming)
            bind(.integer(sqlite3_column_int64(row, 6)), at: 6, to: ownTiming)
            bind(.integer(sqlite3_column_int64(row, 7)), at: 7, to: ownTiming)
            guard sqlite3_step(ownTiming) == SQLITE_ROW, sqlite3_column_int64(ownTiming, 0) == 1 else { return (nil, nil) }
            return (sqlite3_column_type(ownTiming, 1) == SQLITE_NULL ? nil : sqlite3_column_int64(ownTiming, 1),
                    sqlite3_column_type(ownTiming, 2) == SQLITE_NULL ? nil : sqlite3_column_int64(ownTiming, 2))
        }

        var rows: [UsageRequestRow] = []
        // Counted separately from `rows`: a row whose tool or harness no
        // longer decodes is skipped, but it still consumed one of the LIMIT
        // slots and must still advance the cursor, or the next page would
        // start on top of it forever.
        var stepped = 0
        var lastKey: UsageRequestCursor?
        while sqlite3_step(statement) == SQLITE_ROW {
            stepped += 1
            lastKey = UsageRequestCursor(
                ts: sqlite3_column_int64(statement, 2),
                id: sqlite3_column_int64(statement, 0)
            )
            // A row written before the harness dimension existed has a NULL
            // harness; the tool's default is the same value the migration
            // would have backfilled. Only the misc providers have no harness
            // at all, and they never reach this ledger.
            guard let rawTool = columnText(statement, 1),
                  let tool = ToolType(rawValue: rawTool),
                  let model = columnText(statement, 3),
                  let harness = columnText(statement, 12).flatMap(Harness.init(rawValue:))
                    ?? Harness.defaultHarness(for: tool)
            else { continue }
            let device = includesRemote ? columnText(statement, 16) : syncAttachment?.localDevice
            var durationMs = sqlite3_column_type(statement, 13) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 13)
            var firstTokenMs = sqlite3_column_type(statement, 14) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 14)
            if durationMs == nil, sqlite3_column_int64(statement, 0) < 0, let ownDevice, device == ownDevice {
                (durationMs, firstTokenMs) = localTiming(statement, tool: rawTool, model: model)
            }
            rows.append(
                UsageRequestRow(
                    id: sqlite3_column_int64(statement, 0),
                    date: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 2))),
                    tool: tool,
                    harness: harness,
                    model: model,
                    freshInput: sqlite3_column_int64(statement, 4),
                    output: sqlite3_column_int64(statement, 5),
                    cacheRead: sqlite3_column_int64(statement, 6),
                    cacheCreation: sqlite3_column_int64(statement, 7),
                    costMicros: sqlite3_column_type(statement, 8) == SQLITE_NULL
                        ? nil : sqlite3_column_int64(statement, 8),
                    serviceTier: columnText(statement, 9),
                    sessionId: sqlite3_column_int64(statement, 0) > 0 ? columnText(statement, 10) : nil,
                    sourceKey: columnText(statement, 11),
                    durationMs: durationMs,
                    firstTokenMs: firstTokenMs,
                    status: columnText(statement, 15).flatMap(UsageRequestStatus.init(rawValue:)),
                    deviceID: device,
                    syncedProjectPath: includesRemote ? columnText(statement, 17) : nil
                )
            )
        }
        return UsageRequestPage(
            rows: rows,
            totalCount: total,
            pageSize: size,
            cursor: cursor,
            // A short page is the end of the sequence; a full one may not be.
            nextCursor: stepped == size ? lastKey : nil
        )
    }

    /// Per-device detail in the half-open interval [start, end), at the
    /// ledger's whole-second precision. Cursor and Grok Bot are account-wide.
    /// Each page uses the existing time index on this actor; no total count,
    /// UI cache, rollup, or open transaction is carried across pages.
    public func usageSyncPage(
        from start: Date, to end: Date, after cursor: UsageRequestCursor? = nil, pageSize: Int
    ) throws -> UsageSyncPage {
        try Task.checkCancellation()
        guard let lower = Int64(exactly: start.timeIntervalSince1970.rounded(.up)),
              let upper = Int64(exactly: end.timeIntervalSince1970.rounded(.up)),
              lower < upper else { return UsageSyncPage(events: [], nextCursor: nil) }

        let limit = min(max(1, pageSize), 1_000)
        let keyset = cursor == nil ? "" : " AND (ts, id) < (?, ?)"
        let statement = try prepare(
            """
            SELECT id, ts, tool, harness, model, COALESCE(native_session_id, session_id),
                   fresh_input, output, cache_read, cache_creation, COALESCE(cache_creation_1h, 0),
                   CASE WHEN cost_source = 'reported' THEN cost_micros END, service_tier,
                   status, project, native_identity, usage_parser_version, cost_micros, day
              FROM usage_events
             WHERE ts >= ? AND ts < ?\(keyset)
             ORDER BY ts DESC, id DESC LIMIT ?
            """
        )
        defer { sqlite3_finalize(statement) }
        var bindings: [Binding] = [.integer(lower), .integer(upper)]
        if let cursor { bindings += [.integer(cursor.ts), .integer(cursor.id)] }
        bindings.append(.integer(Int64(limit + 1)))
        bindAll(bindings, to: statement)

        let decoder = JSONDecoder()
        var events: [UsageSyncEvent] = []
        var last: UsageRequestCursor?
        var stepped = 0
        while true {
            try Task.checkCancellation()
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return UsageSyncPage(events: events, nextCursor: nil) }
            guard step == SQLITE_ROW else { throw UsageLedgerError.statement }
            if stepped == limit { return UsageSyncPage(events: events, nextCursor: last) }
            stepped += 1
            let timestamp = sqlite3_column_int64(statement, 1)
            last = UsageRequestCursor(ts: timestamp, id: sqlite3_column_int64(statement, 0))
            // Count the physical row against the limit, so account-wide
            // traffic cannot turn a page into an unbounded scan.
            guard let tool = columnText(statement, 2).flatMap(ToolType.init(rawValue:)),
                  tool != .cursor,
                  let harness = columnText(statement, 3).flatMap(Harness.init(rawValue:))
                    ?? Harness.defaultHarness(for: tool),
                  let model = columnText(statement, 4)
            else { continue }
            if harness == .cursor || harness == .grokBot { continue }
            let identity = columnText(statement, 15).flatMap {
                try? decoder.decode(UsageNativeIdentity.self, from: Data($0.utf8))
            }
            events.append(UsageSyncEvent(
                date: Date(timeIntervalSince1970: TimeInterval(timestamp)), harness: harness, model: model,
                sessionId: columnText(statement, 5),
                freshInput: sqlite3_column_int64(statement, 6), output: sqlite3_column_int64(statement, 7),
                cacheRead: sqlite3_column_int64(statement, 8), cacheCreation: sqlite3_column_int64(statement, 9),
                cacheCreation1h: sqlite3_column_int64(statement, 10),
                reportedCostMicros: sqlite3_column_type(statement, 11) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(statement, 11),
                accountedCostMicros: sqlite3_column_type(statement, 17) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(statement, 17),
                sourceDay: columnText(statement, 18) ?? "",
                serviceTier: columnText(statement, 12),
                status: columnText(statement, 13).flatMap(UsageRequestStatus.init(rawValue:)),
                projectPath: columnText(statement, 14), nativeIdentity: identity,
                parserVersion: Int(sqlite3_column_int(statement, 16))
            ))
        }
    }

    /// Per-provider totals, detail ∪ rollups, heaviest first.
    public func providerStats(_ filter: UsageQueryFilter) async throws -> [UsageProviderStat] {
        let preparedAdoption = try await prepareSelection(filter.devices)
        var totals: [ToolType: (requests: Int, tokens: Int64, cost: Int64)] = [:]
        try forEachGroup(filter, preparedAdoption, column: "tool") { key, requests, tokens, cost in
            guard let tool = ToolType(rawValue: key) else { return }
            totals[tool, default: (0, 0, 0)].requests += requests
            totals[tool, default: (0, 0, 0)].tokens += tokens
            totals[tool, default: (0, 0, 0)].cost += cost
        }
        return totals
            .map {
                UsageProviderStat(
                    tool: $0.key, requests: $0.value.requests,
                    totalTokens: $0.value.tokens, costMicros: $0.value.cost
                )
            }
            .sorted {
                $0.totalTokens == $1.totalTokens
                    ? $0.tool.rawValue < $1.tool.rawValue
                    : $0.totalTokens > $1.totalTokens
            }
    }

    /// Per-harness totals, detail ∪ rollups.
    ///
    /// Grouped by `(tool, harness)` so a row whose harness predates the
    /// dimension still resolves through `Harness.defaultHarness(for:)`. The
    /// caller folds the groups together with
    /// `UsageHarnessStat.mergedByHarness`, which is where the display order
    /// is decided.
    public func harnessStats(_ filter: UsageQueryFilter) async throws -> [UsageHarnessStat] {
        let preparedAdoption = try await prepareSelection(filter.devices)
        var rows: [UsageHarnessStat] = []
        try forEachGroup(filter, preparedAdoption, columns: ["tool", "harness"]) { keys, requests, tokens, cost in
            guard keys.count == 2,
                  let rawTool = keys[0],
                  let tool = ToolType(rawValue: rawTool)
            else { return }
            let resolved = keys[1].flatMap(Harness.init(rawValue:))
                ?? Harness.defaultHarness(for: tool)
            guard let resolved else { return }
            rows.append(
                UsageHarnessStat(
                    harness: resolved, requests: requests,
                    totalTokens: tokens, costMicros: cost
                )
            )
        }
        return UsageHarnessStat.mergedByHarness(rows)
    }

    /// Per-model totals, detail ∪ rollups, heaviest first.
    public func modelStats(_ filter: UsageQueryFilter) async throws -> [UsageModelStat] {
        let preparedAdoption = try await prepareSelection(filter.devices)
        var totals: [String: (requests: Int, tokens: Int64, cost: Int64)] = [:]
        try forEachGroup(filter, preparedAdoption, column: "model") { key, requests, tokens, cost in
            guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            totals[key, default: (0, 0, 0)].requests += requests
            totals[key, default: (0, 0, 0)].tokens += tokens
            totals[key, default: (0, 0, 0)].cost += cost
        }
        return totals
            .map { entry in
                UsageModelStat(
                    model: entry.key,
                    requests: entry.value.requests,
                    totalTokens: entry.value.tokens,
                    costMicros: entry.value.cost,
                    avgCostMicrosPerRequest: UsageModelStat.averageMicros(
                        total: entry.value.cost, requests: entry.value.requests
                    )
                )
            }
            .sorted {
                $0.totalTokens == $1.totalTokens
                    ? $0.model < $1.model
                    : $0.totalTokens > $1.totalTokens
            }
    }

    /// Per-day per-model totals for one tool, detail rows and daily rollups
    /// combined, restricted to the given day keys (this ledger's own
    /// `yyyy-MM-dd` local-day format — the same format `CostHistoryStore`
    /// uses, see `dayString(for:)`). Used to backfill the model mix of
    /// persisted history days whose source logs have already rotated away.
    public func dayModelBreakdowns(
        tool: ToolType,
        days: Set<String>
    ) throws -> [String: [CostSnapshot.ModelBreakdown]] {
        guard !days.isEmpty else { return [:] }
        var totals: [String: [String: (tokens: Int64, costMicros: Int64)]] = [:]
        // The day keys go into the SQL predicate so the database aggregates
        // only the missing days — this runs on every launch while any day
        // stays unfillable, and a whole-tool scan would hold the ledger
        // actor against Workbench queries for nothing. Chunked to stay far
        // below SQLite's bound-variable limit.
        let sortedDays = days.sorted()
        let dayChunks = stride(from: 0, to: sortedDays.count, by: 500).map {
            Array(sortedDays[$0..<min($0 + 500, sortedDays.count)])
        }
        for table in ["usage_events", "usage_daily_rollups"] {
            for chunk in dayChunks {
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let statement = try prepare(
                    """
                    SELECT day, model,
                           COALESCE(SUM(fresh_input + output + cache_read + cache_creation), 0),
                           COALESCE(SUM(cost_micros), 0)
                      FROM \(table)
                     WHERE tool = ? AND TRIM(model) <> '' AND day IN (\(placeholders))
                     GROUP BY day, model
                    """
                )
                defer { sqlite3_finalize(statement) }
                bindAll([.text(tool.rawValue)] + chunk.map { .text($0) }, to: statement)
                while sqlite3_step(statement) == SQLITE_ROW {
                    guard let day = columnText(statement, 0),
                          let model = columnText(statement, 1) else { continue }
                    var entry = totals[day, default: [:]][model] ?? (0, 0)
                    entry.tokens += sqlite3_column_int64(statement, 2)
                    entry.costMicros += sqlite3_column_int64(statement, 3)
                    totals[day, default: [:]][model] = entry
                }
            }
        }
        return totals.mapValues { models in
            models
                .map {
                    CostSnapshot.ModelBreakdown(
                        modelName: $0.key,
                        costUSD: Double($0.value.costMicros) / 1_000_000,
                        totalTokens: Int($0.value.tokens)
                    )
                }
                .sorted { $0.costUSD > $1.costUSD }
        }
    }

    /// Per-project totals from request-level evidence, heaviest first.
    ///
    /// Daily rollups intentionally do not carry a project dimension: project
    /// paths are local session metadata and are only promised for the ledger's
    /// detail window (currently 30 days). Callers should label that boundary
    /// instead of presenting a partial all-time ranking.
    public func projectStats(_ filter: UsageQueryFilter) throws -> [UsageProjectStat] {
        let detail = detailPredicate(filter)
        let statement = try prepare(
            """
            SELECT project, COUNT(*),
                   COALESCE(SUM(fresh_input + output + cache_read + cache_creation), 0),
                   COALESCE(SUM(cost_micros), 0)
              FROM \(detailTable(filter.devices))
             WHERE \(detail.sql) AND project IS NOT NULL AND TRIM(project) <> ''
             GROUP BY project
            """
        )
        defer { sqlite3_finalize(statement) }
        bindAll(detail.bindings, to: statement)
        var rows: [UsageProjectStat] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let path = columnText(statement, 0) else { continue }
            rows.append(
                UsageProjectStat(
                    path: path,
                    requests: Int(sqlite3_column_int64(statement, 1)),
                    totalTokens: sqlite3_column_int64(statement, 2),
                    costMicros: sqlite3_column_int64(statement, 3)
                )
            )
        }
        return rows.sorted {
            $0.totalTokens == $1.totalTokens
                ? $0.path.localizedStandardCompare($1.path) == .orderedAscending
                : $0.totalTokens > $1.totalTokens
        }
    }

    /// Every model name the ledger knows about, detail ∪ rollups, sorted.
    /// Intended to populate a filter picker, so it deliberately ignores the
    /// date range.
    public func availableModels(
        tools: [ToolType]? = nil,
        harnesses: [Harness]? = nil,
        devices: UsageDeviceSelection = .all
    ) throws -> [String] {
        if let tools, tools.isEmpty { return [] }
        if let harnesses, harnesses.isEmpty { return [] }
        let key = Self.pickerCacheKey(tools: tools, harnesses: harnesses) + String(describing: devices)
        prunePickerCacheIfStale()
        if let cached = availableModelsCache[key] { return cached }
        var clauses = ["TRIM(model) <> ''"]
        var bindings: [Binding] = []
        if let tools {
            clauses.append("tool IN (\(placeholders(tools.count)))")
            bindings.append(contentsOf: tools.map { .text($0.rawValue) })
        }
        if let harnesses {
            clauses.append("harness IN (\(placeholders(harnesses.count)))")
            bindings.append(contentsOf: harnesses.map { .text($0.rawValue) })
        }
        let clause = " WHERE " + clauses.joined(separator: " AND ")
        let statement = try prepare(
            """
            SELECT model FROM \(detailTable(devices))\(clause) AND \(Self.succeededOrUnknownSQL)
            UNION
            SELECT model FROM \(rollupTable(devices))\(clause) AND requests > 0
            ORDER BY 1
            """
        )
        defer { sqlite3_finalize(statement) }
        bindAll(bindings + bindings, to: statement)
        var models: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let model = columnText(statement, 0) { models.append(model) }
        }
        availableModelsCache[key] = models
        return models
    }

    /// Cache key for the two range-independent picker queries. The date range
    /// is deliberately absent: neither query looks at it.
    private static func pickerCacheKey(tools: [ToolType]?, harnesses: [Harness]?) -> String {
        let toolKey = tools.map { $0.map(\.rawValue).joined(separator: ",") } ?? "*"
        let harnessKey = harnesses.map { $0.map(\.rawValue).joined(separator: ",") } ?? "*"
        return toolKey + "|" + harnessKey
    }

    /// Drop the picker caches when the ledger's content has moved under them.
    private func prunePickerCacheIfStale() {
        guard pickerCacheRevision != contentRevision() else { return }
        pickerCacheRevision = contentRevision()
        availableModelsCache.removeAll(keepingCapacity: true)
        earliestUsageCache.removeAll(keepingCapacity: true)
    }

    /// Earliest retained fact for an optional SubProvider filter. The All
    /// preset uses this real boundary instead of manufacturing decades of
    /// empty trend buckets from a distant sentinel date.
    /// Usage attributed to one quota pool since `from`, for the window-size
    /// estimate (`QuotaCapacityEstimator`), plus what the ledger knows about
    /// its own coverage of that start.
    ///
    /// Cost: one range scan of `usage_events_tool_ts_idx` (`tool = ? AND ts
    /// BETWEEN ? AND ?`), filtered by harness and — for a model-scoped pool —
    /// a case-insensitive substring of the model, so the work is the rows of
    /// one tool inside one window (a week at most) rather than the table.
    /// Local coverage uses two `MIN` lookups and the detail floor. Peers
    /// establish coverage with eligible indexed detail in the same window.
    /// Request rows only: a
    /// window start inside a folded day is reported through `detailFloorDay`
    /// and judged unreliable by the estimator rather than half counted.
    public func quotaWindowUsage(
        tool: ToolType,
        harnesses: [Harness],
        modelSubstrings: [String]?,
        from: Date,
        to: Date,
        devices: UsageDeviceSelection = .local,
        capacitySources: QuotaCapacitySources? = nil,
        windowStart: Date? = nil
    ) throws -> QuotaWindowLedgerUsage {
        let startSecond = Int64(from.timeIntervalSince1970.rounded(.down))
        let endSecond = Int64(to.timeIntervalSince1970.rounded(.down))
        var clauses = ["tool = ?", "ts >= ?", "ts < ?"]
        var bindings: [Binding] = [.text(tool.rawValue), .integer(startSecond), .integer(endSecond)]
        if !harnesses.isEmpty {
            clauses.append("harness IN (\(placeholders(harnesses.count)))")
            bindings.append(contentsOf: harnesses.map { .text($0.rawValue) })
        }
        let patterns = (modelSubstrings ?? []).map { $0.lowercased() }.filter { !$0.isEmpty }
        if !patterns.isEmpty {
            clauses.append("(" + patterns.map { _ in "lower(model) LIKE ?" }.joined(separator: " OR ") + ")")
            bindings.append(contentsOf: patterns.map { .text("%" + $0 + "%") })
        }
        clauses.append(Self.succeededOrUnknownSQL)
        let predicate = clauses.joined(separator: " AND ")
        var usage = QuotaWindowLedgerUsage(
            requests: 0, unpricedRequests: 0, tokens: 0, costMicros: 0,
            earliestUsageAt: try earliestPrepared(tools: [tool], harnesses: harnesses.isEmpty ? nil : harnesses,
                                                   devices: .local),
            detailFloorDay: try detailFloorDay(for: tool), windowStartDay: dayString(for: from)
        )
        let scope = syncAttachment
        let attribution: (devices: UsageDeviceSelection, writers: Set<String>)
        if let capacitySources, let windowStart {
            let first = try firstPeerQuotaUsage(tool: tool, windowStart: windowStart, countedFrom: from, to: to)
            attribution = capacitySources.selection(for: first, countedFrom: from)
        } else {
            attribution = (devices, [])
        }
        let peers = selectedPeers(attribution.devices).filter { $0 != scope?.localDevice && scope?.excludedDevices.contains($0) != true }
        var indexedDevices = peers
        if let scope, scope.published, !peers.isEmpty { indexedDevices.append(scope.localDevice) }
        let deviceRows = indexedDevices.map { _ in "(?)" }.joined(separator: ", ")
        let deviceCTE = "WITH capacity_devices(device) AS (VALUES \(deviceRows))"
        let deviceBindings = indexedDevices.map(Binding.text)
        // Re-rank only when a global winner exists outside the selection.
        // A request with no winner may be suppressed by unpublished local
        // detail or a replacement, so a losing copy is not sufficient.
        // Keep the outer scan on the time range rather than the device index.
        let selectedWinner = """
            EXISTS (SELECT 1 FROM capacity_devices WHERE device=candidate.device)
            AND (candidate.winner=1 OR (
                EXISTS (SELECT 1 FROM device_usage.usage_remote_events AS global_winner
                         WHERE global_winner.native_id=candidate.native_id
                           AND global_winner.winner=1
                           AND global_winner.device NOT IN (SELECT device FROM capacity_devices))
                AND candidate.id=(
                    SELECT e.id FROM device_usage.usage_remote_events AS e
                     WHERE e.native_id=candidate.native_id
                       AND e.device IN (SELECT device FROM capacity_devices)
                       AND \(SyncStore.usageWinnerEligibility(replacementsTable: "device_usage.usage_replacements"))
                     ORDER BY \(SyncStore.usageWinnerOrder) LIMIT 1
                )
            ))
            """
        let nextLocal = try scalarText(
            "SELECT MIN(ts) FROM main.usage_events WHERE tool = ? AND ts >= ?",
            [.text(tool.rawValue), .integer(endSecond)]
        ).flatMap(Int64.init)
        let nextRemote: Int64?
        if indexedDevices.isEmpty {
            nextRemote = nil
        } else {
            nextRemote = try scalarText(
                """
                \(deviceCTE)
                SELECT MIN(ts) FROM device_usage.usage_remote_events AS candidate
                 WHERE ts >= ? AND tool = ? AND \(selectedWinner)
                """,
                deviceBindings + [.integer(endSecond), .text(tool.rawValue)]
            ).flatMap(Int64.init)
        }
        if let next = [nextLocal, nextRemote].compactMap({ $0 }).min() {
            usage.nextEventAt = Date(timeIntervalSince1970: TimeInterval(next))
        }

        func add(_ tokens: Int64, _ micros: Int64?) {
            usage.requests += 1
            usage.tokens += tokens
            if let micros { usage.costMicros += micros } else { usage.unpricedRequests += 1 }
        }
        func cost(_ row: OpaquePointer, _ index: Int32) -> Int64? {
            sqlite3_column_type(row, index) == SQLITE_NULL ? nil : sqlite3_column_int64(row, index)
        }

        // The published view can count this Mac's indexed copy even when its
        // original row is no longer present. Rank only among selected devices
        // when the global winner is outside the capacity estimate.
        // Raw rows can still supply unpublished detail and local-only IDs.
        var ids: Set<String> = []
        var indexedStarts: [String: Date] = [:]
        func readIndexed() throws {
            guard !indexedDevices.isEmpty else { return }
            // Rows before a refill can establish coverage inside the quota
            // window. They contribute neither usage nor deduplication IDs.
            var indexedBindings = bindings
            indexedBindings[1] = .integer(Int64(min(windowStart ?? from, from).timeIntervalSince1970.rounded(.down)))
            let remote = try prepare(
                """
                \(deviceCTE)
                SELECT native_id, fresh_input + output + cache_read + cache_creation, cost_micros, device, ts
                  FROM device_usage.usage_remote_events AS candidate
                 WHERE \(predicate) AND native_id IS NOT NULL AND \(selectedWinner)
                """
            )
            defer { sqlite3_finalize(remote) }
            bindAll(deviceBindings + indexedBindings, to: remote)
            while true {
                let step = sqlite3_step(remote)
                if step == SQLITE_DONE { return }
                guard step == SQLITE_ROW else { throw UsageLedgerError.statement }
                let second = sqlite3_column_int64(remote, 4)
                let counted = second >= startSecond
                if counted {
                    guard let id = columnText(remote, 0), ids.insert(id).inserted else { continue }
                    add(sqlite3_column_int64(remote, 1), cost(remote, 2))
                }
                guard let owner = columnText(remote, 3) else { continue }
                let isPeer = owner != scope?.localDevice
                if isPeer || counted {
                    let date = Date(timeIntervalSince1970: TimeInterval(second))
                    indexedStarts[owner] = min(indexedStarts[owner] ?? date, date)
                }
                if isPeer && counted {
                    usage.syncedRequests += 1
                    usage.contributingDevices.insert(owner)
                }
            }
        }
        if scope?.published == true { try readIndexed() }
        let local = try prepare(
            """
            SELECT harness, native_identity, fresh_input + output + cache_read + cache_creation, cost_micros
              FROM main.usage_events WHERE \(predicate)
             ORDER BY usage_parser_version DESC, id DESC
            """
        )
        defer { sqlite3_finalize(local) }
        bindAll(bindings, to: local)
        let decoder = JSONDecoder()
        while true {
            let step = sqlite3_step(local)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw UsageLedgerError.statement }
            if let harness = columnText(local, 0), let json = columnText(local, 1),
               let native = try? decoder.decode(UsageNativeIdentity.self, from: Data(json.utf8)),
               let id = SyncUsage.id(harness: harness, native: native),
               !ids.insert(id).inserted { continue }
            add(sqlite3_column_int64(local, 2), cost(local, 3))
        }
        if scope?.published != true { try readIndexed() }
        if usage.syncedRequests > 0 {
            let starts = usage.contributingDevices.compactMap { indexedStarts[$0] }
            let publishedLocalStart = scope.flatMap { indexedStarts[$0.localDevice] }
            usage.earliestUsageAt = [usage.earliestUsageAt, publishedLocalStart, starts.min()].compactMap { $0 }.min()
            let deadline = from.addingTimeInterval(QuotaCapacityEstimator.coverageSlackSeconds)
            usage.syncedCoverageIsComplete = try quotaCapacityReady(for: tool)
                && quotaCapacityScanIsComplete(for: tool)
                && starts.count == usage.contributingDevices.count
                && starts.allSatisfy { $0 <= deadline }
        }
        usage.includesUnverifiedWriterUsage = !usage.contributingDevices.isDisjoint(with: attribution.writers)
        return usage
    }

    /// §7.4 is provider-wide and applies even to a peer whose rows lost
    /// deduplication or whose model does not draw on the selected quota bucket.
    private func firstPeerQuotaUsage(tool: ToolType, windowStart: Date, countedFrom: Date, to: Date)
        throws -> [String: Int64] {
        guard let scope = syncAttachment else { return [:] }
        // Revoked devices can still have retained usage for general reports.
        // Only active peers participate in account attribution for capacity.
        let peers = selectedPeers(.all).filter { $0 != scope.localDevice && !scope.revokedDevices.contains($0) }
        guard !peers.isEmpty else { return [:] }
        let statement = try prepare("""
            SELECT device, MIN(ts)
              FROM device_usage.usage_remote_events
             WHERE tool=? AND ts>=? AND ts<? AND device IN (\(placeholders(peers.count)))
             GROUP BY device HAVING MAX(ts)>=?
            """)
        defer { sqlite3_finalize(statement) }
        bindAll([.text(tool.rawValue), .integer(Int64(windowStart.timeIntervalSince1970.rounded(.down))),
                 .integer(Int64(to.timeIntervalSince1970.rounded(.down)))]
                + peers.map(Binding.text) + [.integer(Int64(countedFrom.timeIntervalSince1970.rounded(.down)))],
                to: statement)
        var first: [String: Int64] = [:]
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return first }
            guard step == SQLITE_ROW, let owner = columnText(statement, 0) else { throw UsageLedgerError.statement }
            first[owner] = sqlite3_column_int64(statement, 1)
        }
    }

    public func earliestUsageDate(
        tools: [ToolType]? = nil,
        harnesses: [Harness]? = nil,
        devices: UsageDeviceSelection = .all
    ) async throws -> Date? {
        let preparedAdoption = try await prepareSelection(devices)
        return try earliestPrepared(preparedAdoption, tools: tools, harnesses: harnesses, devices: devices)
    }

    private func earliestPrepared(
        _ preparedAdoption: AdoptedUsage? = nil,
        tools: [ToolType]? = nil,
        harnesses: [Harness]? = nil,
        devices: UsageDeviceSelection = .all
    ) throws -> Date? {
        #if DEBUG
        if failEarliest { failEarliest = false; throw UsageAuthoritySnapshotError.closed }
        #endif
        if let tools, tools.isEmpty { return nil }
        if let harnesses, harnesses.isEmpty { return nil }
        let key = Self.pickerCacheKey(tools: tools, harnesses: harnesses) + String(describing: devices)
        prunePickerCacheIfStale()
        if let cached = earliestUsageCache[key] { return cached }
        if let scope = syncAttachment, let adopted = scope.adopted, !devices.usesLocalLedger {
            let effective = Self.floorCheckTools(tools: tools, harnesses: harnesses)
            return try (preparedAdoption ?? adopted).rows(devices, local: scope.localDevice, retainedOnly: true).filter { effective?.contains($0.tool) != false }
                .map(\.day).min().flatMap(dayFormatter.date(from:))
        }
        if let table = authorityTable(devices) {
            let effective = Self.floorCheckTools(tools: tools, harnesses: harnesses)
            let predicate = effective.map { " WHERE tool IN (\(placeholders($0.count)))" } ?? ""
            let bindings = effective?.map { Binding.text($0.rawValue) } ?? []
            let costStart = try scalarText("SELECT MIN(day) FROM \(table)\(predicate)", bindings)
            let allDates = UsageQueryFilter(range: DateInterval(start: .distantPast, end: .distantFuture),
                                            tools: tools, harnesses: harnesses, devices: devices)
            let tokenStart = try publishedLedgerTokenDays(allDates, first: "1970-01-01", last: "9999-12-30")?
                .keys.map(\.day).min()
            let date = [costStart, tokenStart].compactMap { $0 }.min().flatMap(dayFormatter.date(from:))
            earliestUsageCache[key] = date
            return date
        }
        var clauses: [String] = []
        var bindings: [Binding] = []
        if let tools {
            clauses.append("tool IN (\(placeholders(tools.count)))")
            bindings.append(contentsOf: tools.map { .text($0.rawValue) })
        }
        if let harnesses {
            clauses.append("harness IN (\(placeholders(harnesses.count)))")
            bindings.append(contentsOf: harnesses.map { .text($0.rawValue) })
        }
        let clause = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")

        let detail = try prepare("SELECT MIN(ts) FROM \(detailTable(devices))\(clause)")
        defer { sqlite3_finalize(detail) }
        bindAll(bindings, to: detail)
        let detailStart: Date? = if sqlite3_step(detail) == SQLITE_ROW,
                                    sqlite3_column_type(detail, 0) != SQLITE_NULL {
            Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(detail, 0)))
        } else {
            nil
        }

        let rollup = try prepare("SELECT MIN(day) FROM \(rollupTable(devices))\(clause)")
        defer { sqlite3_finalize(rollup) }
        bindAll(bindings, to: rollup)
        let rollupStart: Date? = if sqlite3_step(rollup) == SQLITE_ROW,
                                    let raw = columnText(rollup, 0) {
            dayFormatter.date(from: raw)
        } else {
            nil
        }

        let earliest: Date? = switch (detailStart, rollupStart) {
        case let (detail?, rollup?): min(detail, rollup)
        case let (detail?, nil): detail
        case let (nil, rollup?): rollup
        case (nil, nil): nil
        }
        earliestUsageCache[key] = earliest
        return earliest
    }

    private func forEachGroup(
        _ filter: UsageQueryFilter, _ preparedAdoption: AdoptedUsage?,
        column: String,
        _ body: (String, Int, Int64, Int64) -> Void
    ) throws {
        try forEachGroup(filter, preparedAdoption, columns: [column]) { keys, requests, tokens, cost in
            guard let key = keys.first ?? nil else { return }
            body(key, requests, tokens, cost)
        }
    }

    /// Grouped totals over detail ∪ rollups. `columns` is the GROUP BY, and
    /// each key arrives as `String?` because `harness` is nullable on detail
    /// rows written before that dimension existed.
    private func forEachGroup(
        _ filter: UsageQueryFilter, _ preparedAdoption: AdoptedUsage?,
        columns: [String],
        _ body: ([String?], Int, Int64, Int64) -> Void
    ) throws {
        let keyList = columns.joined(separator: ", ")
        let offset = Int32(columns.count)
        func emit(_ statement: OpaquePointer) {
            let keys = (0..<offset).map { columnText(statement, $0) }
            body(
                keys,
                Int(sqlite3_column_int64(statement, offset)),
                sqlite3_column_int64(statement, offset + 1),
                sqlite3_column_int64(statement, offset + 2)
            )
        }

        let detail = detailPredicate(filter)
        let detailStatement = try prepare(
            """
            SELECT \(keyList), COUNT(*),
                   COALESCE(SUM(fresh_input + output + cache_read + cache_creation), 0),
                   COALESCE(SUM(cost_micros), 0)
              FROM \(detailTable(filter.devices)) WHERE \(detail.sql) GROUP BY \(keyList)
            """
        )
        defer { sqlite3_finalize(detailStatement) }
        bindAll(detail.bindings, to: detailStatement)
        if let authoritative = try authorityDays(filter, preparedAdoption) {
            var counts: [[String?]: Int] = [:]
            while sqlite3_step(detailStatement) == SQLITE_ROW {
                let keys = (0..<offset).map { columnText(detailStatement, $0) }
                counts[keys] = Int(sqlite3_column_int64(detailStatement, offset))
            }
            func add(_ keys: [String?], tokens: Int64, micros: Int64) {
                body(keys, counts.removeValue(forKey: keys) ?? 0, tokens, micros)
            }
            for day in authoritative {
                switch columns {
                case ["model"]:
                    for model in day.models { add([model.name], tokens: model.tokens, micros: model.micros) }
                case ["tool", "harness"]:
                    add([day.tool.rawValue, Harness.defaultHarness(for: day.tool)?.rawValue],
                        tokens: day.tokens, micros: day.micros)
                default:
                    add([day.tool.rawValue], tokens: day.tokens, micros: day.micros)
                }
            }
            for (keys, count) in counts { body(keys, count, 0, 0) }
            return
        }
        while sqlite3_step(detailStatement) == SQLITE_ROW {
            emit(detailStatement)
        }
        guard let rollup = rollupPredicate(filter) else { return }
        let statement = try prepare(
            """
            SELECT \(keyList), COALESCE(SUM(requests), 0),
                   COALESCE(SUM(fresh_input + output + cache_read + cache_creation), 0),
                   COALESCE(SUM(cost_micros), 0)
              FROM \(rollupTable(filter.devices)) WHERE \(rollup.sql) GROUP BY \(keyList)
            """
        )
        defer { sqlite3_finalize(statement) }
        bindAll(rollup.bindings, to: statement)
        while sqlite3_step(statement) == SQLITE_ROW {
            emit(statement)
        }
    }

    // MARK: - Predicates

    private struct Predicate {
        let sql: String
        let bindings: [Binding]
    }

    private struct Accumulator {
        var freshInput: Int64 = 0
        var output: Int64 = 0
        var cacheRead: Int64 = 0
        var cacheCreation: Int64 = 0
        var cost: Int64 = 0
        var unattributed: Int64 = 0

        static let zero = Accumulator()

        mutating func add(_ statement: OpaquePointer, offset: Int32) {
            freshInput += sqlite3_column_int64(statement, offset)
            output += sqlite3_column_int64(statement, offset + 1)
            cacheRead += sqlite3_column_int64(statement, offset + 2)
            cacheCreation += sqlite3_column_int64(statement, offset + 3)
            cost += sqlite3_column_int64(statement, offset + 4)
        }
    }

    /// Totals, breakdowns and trends (`listing == false`) always count the
    /// requests that did not fail, whatever `filter.statuses` says: a failed
    /// request is never in a request, token or cost total. Only the rows a
    /// caller lists (`requestPage`) and the failed count follow
    /// `statuses`, so asking for `['failed']` lists the failed requests
    /// without turning them into requests.
    private func detailPredicate(_ filter: UsageQueryFilter, listing: Bool = false) -> Predicate {
        if filter.tools?.isEmpty == true
            || filter.harnesses?.isEmpty == true
            || filter.models?.isEmpty == true {
            return Predicate(sql: "0", bindings: [])
        }
        var clauses = ["ts >= ?", "ts < ?"]
        var bindings: [Binding] = [
            .integer(Int64(filter.range.start.timeIntervalSince1970.rounded(.down))),
            .integer(Int64(filter.range.end.timeIntervalSince1970.rounded(.up)))
        ]
        // A listing keeps exactly the asked statuses (`nil` status =
        // unknown); without a status filter, and in every total, a failed
        // request is left out.
        if listing, let statuses = filter.statuses {
            if statuses.isEmpty { return Predicate(sql: "0", bindings: []) }
            clauses.append("COALESCE(status, '') IN (\(placeholders(statuses.count)))")
            bindings.append(contentsOf: statuses.map { .text($0.storedValue) })
        } else {
            clauses.append(Self.succeededOrUnknownSQL)
        }
        if let tools = filter.tools {
            clauses.append("tool IN (\(placeholders(tools.count)))")
            bindings.append(contentsOf: tools.map { .text($0.rawValue) })
        }
        if let harnesses = filter.harnesses {
            clauses.append("harness IN (\(placeholders(harnesses.count)))")
            bindings.append(contentsOf: harnesses.map { .text($0.rawValue) })
        }
        if let models = filter.models {
            clauses.append("model IN (\(placeholders(models.count)))")
            bindings.append(contentsOf: models.map { .text($0) })
        }
        return Predicate(sql: clauses.joined(separator: " AND "), bindings: bindings)
    }

    /// Rollup rows are whole days, so they may only answer for days the
    /// filter covers end to end. A range that starts mid-afternoon simply
    /// does not see that day's rollup — which is correct, because a partial
    /// day cannot be reconstructed from a daily total.
    private func rollupPredicate(
        _ filter: UsageQueryFilter, keepingFailedOnlyDays: Bool = false, includingPartialDays: Bool = false
    ) -> Predicate? {
        guard includesLocal(filter.devices) || syncAttachment?.published == true else { return nil }
        // A rollup holds no failed requests; it answers for totals, which
        // never depend on `statuses` (see `detailPredicate`).
        if filter.tools?.isEmpty == true
            || filter.harnesses?.isEmpty == true
            || filter.models?.isEmpty == true { return nil }
        let startOfStart = calendar.startOfDay(for: filter.range.start)
        let firstFull = includingPartialDays || startOfStart == filter.range.start
            ? startOfStart
            : (calendar.date(byAdding: .day, value: 1, to: startOfStart) ?? startOfStart)
        let endBoundary = calendar.startOfDay(for: filter.range.end)
        let endOffset = includingPartialDays && endBoundary < filter.range.end ? 0 : -1
        guard let lastFull = calendar.date(byAdding: .day, value: endOffset, to: endBoundary),
              lastFull >= firstFull
        else { return nil }

        var clauses = ["day >= ?", "day <= ?"]
        // A day that held only failed requests folds to a row of no
        // requests; it is in no total, model list or breakdown.
        if !keepingFailedOnlyDays {
            let legacy = syncAttachment?.published == true && !filter.devices.usesLocalLedger
            clauses.append(legacy ? "(requests>0 OR cost_micros>0 OR fresh_input+output+cache_read+cache_creation>0)" : "requests > 0")
        }
        var bindings: [Binding] = [.text(dayString(for: firstFull)), .text(dayString(for: lastFull))]
        if let tools = filter.tools {
            clauses.append("tool IN (\(placeholders(tools.count)))")
            bindings.append(contentsOf: tools.map { .text($0.rawValue) })
        }
        if let harnesses = filter.harnesses {
            clauses.append("harness IN (\(placeholders(harnesses.count)))")
            bindings.append(contentsOf: harnesses.map { .text($0.rawValue) })
        }
        if let models = filter.models {
            clauses.append("model IN (\(placeholders(models.count)))")
            bindings.append(contentsOf: models.map { .text($0) })
        }
        return Predicate(sql: clauses.joined(separator: " AND "), bindings: bindings)
    }

    private func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: max(1, count)).joined(separator: ", ")
    }

    private func bucketStarts(for range: DateInterval, bucket: UsageTrendBucket) -> [Date] {
        let component: Calendar.Component
        var cursor: Date
        switch bucket {
        case .hour:
            component = .hour
            cursor = calendar.dateInterval(of: .hour, for: range.start)?.start ?? range.start
        case .sixHours:
            // Walk in six-hour steps from the aligned start below, so the
            // bars sit at 0, 6, 12 and 18 o'clock local.
            component = .hour
            cursor = bucketStart(for: range.start, bucket: .sixHours) ?? range.start
            var out: [Date] = []
            while cursor < range.end, out.count < Self.maximumTrendBuckets {
                out.append(cursor)
                guard let next = calendar.date(byAdding: .hour, value: 6, to: cursor), next > cursor else { break }
                cursor = next
            }
            return out
        case .day:
            component = .day
            cursor = calendar.startOfDay(for: range.start)
        case .week:
            component = .weekOfYear
            cursor = calendar.dateInterval(of: .weekOfYear, for: range.start)?.start
                ?? calendar.startOfDay(for: range.start)
        }
        var out: [Date] = []
        while cursor < range.end, out.count < Self.maximumTrendBuckets {
            out.append(cursor)
            guard let next = calendar.date(byAdding: component, value: 1, to: cursor),
                  next > cursor
            else { break }
            cursor = next
        }
        return out
    }

    private func bucketStart(for date: Date, bucket: UsageTrendBucket) -> Date? {
        switch bucket {
        case .hour:
            calendar.dateInterval(of: .hour, for: date)?.start
        case .sixHours:
            // The six-hour block of the local day the date falls in.
            calendar.dateInterval(of: .hour, for: date).flatMap { hour in
                let sinceMidnight = calendar.dateComponents([.hour], from: calendar.startOfDay(for: date), to: hour.start).hour ?? 0
                return calendar.date(byAdding: .hour, value: -(sinceMidnight % 6), to: hour.start)
            }
        case .day:
            calendar.startOfDay(for: date)
        case .week:
            calendar.dateInterval(of: .weekOfYear, for: date)?.start
        }
    }

    /// Local-calendar day key. Matches `CostAggregator`'s bucketing —
    /// gregorian calendar, `en_US_POSIX` locale, the machine's time zone —
    /// so a ledger day and a snapshot day are always the same day.
    func dayString(for date: Date) -> String {
        dayFormatter.string(from: calendar.startOfDay(for: date))
    }

    // MARK: - SQLite plumbing

    private enum Binding {
        case text(String)
        case integer(Int64)
        case real(Double)
        case null
    }

    private func execute(_ sql: String) throws {
        guard let database, sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw UsageLedgerError.statement
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement
        else { throw UsageLedgerError.statement }
        return statement
    }

    private func run(_ sql: String, _ bindings: [Binding]) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bindAll(bindings, to: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw UsageLedgerError.statement
        }
    }

    private func scalarText(_ sql: String, _ bindings: [Binding]) throws -> String? {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bindAll(bindings, to: statement)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw UsageLedgerError.statement }
        return columnText(statement, 0)
    }

    private func bindAll(_ bindings: [Binding], to statement: OpaquePointer) {
        for (index, value) in bindings.enumerated() {
            bind(value, at: Int32(index + 1), to: statement)
        }
    }

    private func bind(_ value: Binding, at index: Int32, to statement: OpaquePointer) {
        switch value {
        case let .text(text): sqlite3_bind_text(statement, index, text, -1, transient)
        case let .integer(integer): sqlite3_bind_int64(statement, index, integer)
        case let .real(double): sqlite3_bind_double(statement, index, double)
        case .null: sqlite3_bind_null(statement, index)
        }
    }

    private func columnText(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard let raw = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: raw)
    }
}

// MARK: - AntiGravity date corrections

extension UsageEventLedger {
    /// Retain only a source-scoped digest and local day. The receipt has
    /// the same lifetime and transaction boundary as its aggregate.
    private func recordAntigravityFolds(before cutoff: String) throws {
        let rows = try prepare("""
            SELECT session_id, message_id, day FROM usage_events
            WHERE tool = ? AND day < ? AND session_id <> ''
              AND message_id <> '' AND tool NOT IN \(Self.rebuildingToolsSQL)
            """)
        defer { sqlite3_finalize(rows) }
        bindAll([.text(ToolType.antigravity.rawValue), .text(cutoff)], to: rows)
        let insert = try prepare("INSERT OR IGNORE INTO antigravity_folded VALUES(?, ?, ?)")
        defer { sqlite3_finalize(insert) }
        while true {
            let result = sqlite3_step(rows)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW, let source = columnText(rows, 0),
                  let id = columnText(rows, 1), let day = columnText(rows, 2)
            else { throw UsageLedgerError.statement }
            sqlite3_reset(insert)
            let session = PrivacyPreservingHash.fileComponent(prefix: "ag-session", rawValue: source)
            bindAll([.text(session), .text(AntigravityFoldHistory.key(session, id)), .text(day)], to: insert)
            guard sqlite3_step(insert) == SQLITE_DONE else { throw UsageLedgerError.statement }
        }
    }

    func antigravityFolds(sessionID: String) throws -> AntigravityFoldHistory {
        try runReingestMigrationsIfNeeded()
        // The native conversation id survives path aliases and database moves.
        let source = PrivacyPreservingHash.fileComponent(prefix: "ag-session", rawValue: sessionID)
        var result = AntigravityFoldHistory(source: source)
        let rows = try prepare("SELECT request_hash, day FROM antigravity_folded WHERE source_key = ?")
        defer { sqlite3_finalize(rows) }
        bindAll([.text(source)], to: rows)
        while true {
            let step = sqlite3_step(rows)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let key = columnText(rows, 0), let day = columnText(rows, 1),
                  let date = dayFormatter.date(from: day) else { throw UsageLedgerError.statement }
            result.dates[key] = date
        }
        return result
    }

    func legacyAntigravityFiles() throws -> [String: Date] {
        try runReingestMigrationsIfNeeded()
        let rows = try prepare("SELECT file_key, mtime FROM antigravity_legacy_files")
        defer { sqlite3_finalize(rows) }
        var files: [String: Date] = [:]
        while true {
            let step = sqlite3_step(rows)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let file = columnText(rows, 0) else { throw UsageLedgerError.statement }
            files[file] = Date(timeIntervalSince1970: sqlite3_column_double(rows, 1))
        }
        return files
    }

    func antigravityReplayFiles() throws -> Set<String> {
        let rows = try prepare("SELECT file_key FROM antigravity_replay")
        defer { sqlite3_finalize(rows) }
        var keys = Set<String>()
        while true {
            let step = sqlite3_step(rows)
            if step == SQLITE_DONE { return keys }
            guard step == SQLITE_ROW, let key = columnText(rows, 0) else { throw UsageLedgerError.statement }
            keys.insert(key)
        }
    }

    func recoverAntigravityFolds(_ candidates: [AntigravityFoldHistory.Candidate], completed: Set<String>) throws {
        guard !completed.isEmpty else { return }
        try runReingestMigrationsIfNeeded()
        try execute("BEGIN IMMEDIATE")
        do {
            // A second scan may already have committed some of these files.
            // Never spend the same portion of a historical total twice.
            guard completed.isSubset(of: try legacyAntigravityFiles().keys) else {
                throw UsageLedgerError.statement
            }
            var result = AntigravityFoldHistory(source: "")
            var prior: [AntigravityFoldHistory.Candidate] = []
            let days = try prepare("SELECT day, requests, input, output, cache_read, winners FROM antigravity_legacy_days")
            defer { sqlite3_finalize(days) }
            while true {
                let step = sqlite3_step(days)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW, let day = columnText(days, 0), let date = dayFormatter.date(from: day)
                else { throw UsageLedgerError.statement }
                guard let json = columnText(days, 5) else { throw UsageLedgerError.statement }
                prior += try JSONDecoder().decode([AntigravityFoldHistory.Candidate].self, from: Data(json.utf8))
                result.legacyDays[date] = .init(requests: Int(sqlite3_column_int64(days, 1)),
                    input: Int(sqlite3_column_int64(days, 2)), output: Int(sqlite3_column_int64(days, 3)),
                    cache: Int(sqlite3_column_int64(days, 4)))
            }
            let matches = result.recover(prior + candidates)
            let winning = Set(matches.map(\.hash))
            for lost in prior where !lost.hash.isEmpty && !winning.contains(lost.hash) {
                // A late earlier turn displaced this claim. Both the parsed
                // cache and the SQL fingerprint have to admit the released row.
                try run("DELETE FROM antigravity_folded WHERE source_key=? AND request_hash=?",
                        [.text(lost.source), .text(lost.hash)])
                try run("DELETE FROM ingested_files WHERE file_key=? AND tool=?",
                        [.text(lost.file), .text(ToolType.antigravity.rawValue)])
                // The old aggregate can expire before the displaced
                // request. Keep the retry through its actual step day.
                try run("""
                    INSERT INTO antigravity_replay(file_key, day) VALUES (?, ?)
                    ON CONFLICT(file_key) DO UPDATE SET day = MAX(day, excluded.day)
                    """, [.text(lost.file), .text(dayString(for: max(lost.day, lost.step)))])
            }
            for item in matches where !item.hash.isEmpty {
                try Task.checkCancellation()
                try run("INSERT OR IGNORE INTO antigravity_folded VALUES(?, ?, ?)",
                        [.text(item.source), .text(item.hash), .text(dayString(for: item.day))])
            }
            for file in completed {
                try run("DELETE FROM antigravity_legacy_files WHERE file_key = ?", [.text(file)])
            }
            // Unavailable files retain both their fingerprints and the
            // unclaimed portion of each day, even across a restart.
            if try scalarText("SELECT 1 FROM antigravity_legacy_files LIMIT 1", []) == nil {
                try execute("DELETE FROM antigravity_legacy_days")
            } else {
                let grouped = Dictionary(grouping: matches, by: \.day)
                for day in result.legacyDays.keys {
                    let data = try JSONEncoder().encode(grouped[day] ?? [])
                    try run("UPDATE antigravity_legacy_days SET winners=? WHERE day=?",
                            [.text(String(decoding: data, as: UTF8.self)), .text(dayString(for: day))])
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// A zero-byte file is a placeholder only in the absence of
    /// evidence in both the rebuildable scanner and the retained ledger.
    func hasAntigravityUsage(fileKey: String, sessionID: String) throws -> Bool {
        let source = PrivacyPreservingHash.fileComponent(prefix: "ag-session", rawValue: sessionID)
        let tool = Binding.text(ToolType.antigravity.rawValue)
        return try scalarText("""
            SELECT 1 WHERE EXISTS (SELECT 1 FROM usage_events WHERE tool=? AND source_key=?)
                OR EXISTS (SELECT 1 FROM antigravity_folded WHERE source_key=?)
                OR EXISTS (SELECT 1 FROM antigravity_legacy_files WHERE file_key=?)
                OR EXISTS (SELECT 1 FROM antigravity_replay WHERE file_key=?)
                OR EXISTS (SELECT 1 FROM ingested_files WHERE tool=? AND file_key=? AND size>0)
            """, [tool, .text(fileKey), .text(source), .text(fileKey), .text(fileKey),
                  tool, .text(fileKey)]) != nil
    }

    /// A cold cache may still have request-level evidence in the ledger.
    /// Read it before ingest replaces the source.
    func previousAntigravityEvents(fileKey: String) throws -> [CostUsageScanCache.ParsedEvent] {
        let rows = try prepare("""
            SELECT ts, model, fresh_input, output, cache_read, session_id, message_id FROM usage_events
            WHERE tool = ? AND source_key = ? AND message_id <> ''
            """)
        defer { sqlite3_finalize(rows) }
        bindAll([.text(ToolType.antigravity.rawValue), .text(fileKey)], to: rows)
        var events: [CostUsageScanCache.ParsedEvent] = []
        while true {
            let step = sqlite3_step(rows)
            if step == SQLITE_DONE { return events }
            guard step == SQLITE_ROW, let model = columnText(rows, 1) else { throw UsageLedgerError.statement }
            events.append(.init(date: Date(timeIntervalSince1970: sqlite3_column_double(rows, 0)),
                                model: model, input: Int(sqlite3_column_int64(rows, 2)),
                                output: Int(sqlite3_column_int64(rows, 3)), cache: Int(sqlite3_column_int64(rows, 4)),
                                sessionId: columnText(rows, 5), messageId: columnText(rows, 6)))
        }
    }
}

// MARK: - Usage dashboard (read-only)

extension UsageEventLedger {
    /// Request-level groupings behind the Workbench Usage page, for one
    /// filter. Read-only: one streaming pass over the detail rows the filter
    /// selects plus, when no project narrows the query, two `GROUP BY`s over
    /// the daily rollups. `projects` narrows detail rows to those raw project
    /// values; rollups carry no project, so a project filter leaves them out.
    ///
    /// Session totals are a separate call (`dashboardSessionTotals`) because
    /// they do not depend on the filter, only on the ledger's content.
    struct AdoptedReadFailure: Error {
        let cause: Error
    }

    // Capture origin on the ledger actor before preparation can suspend.
    func dashboardRead(_ filter: UsageQueryFilter, projects: [String]?) async throws -> UsageLedgerDashboardFacts {
        let unified = readsAdoptedUsage(filter.devices)
        do { return try await dashboardFacts(filter, projects: projects) }
        catch {
            if unified { throw AdoptedReadFailure(cause: error) }
            throw error
        }
    }

    #if DEBUG
    func failNextRead(dashboard: Bool) {
        if dashboard { failDashboard = true } else { failEarliest = true }
    }
    #endif

    public func dashboardFacts(_ filter: UsageQueryFilter, projects: [String]? = nil) async throws -> UsageLedgerDashboardFacts {
        #if DEBUG
        if failDashboard { failDashboard = false; throw UsageAuthoritySnapshotError.closed }
        #endif
        let preparedAdoption = try await prepareSelection(filter.devices)
        var facts = UsageLedgerDashboardFacts()
        let detail = dashboardDetailPredicate(filter, projects: projects)
        let rollup = projects == nil ? rollupPredicate(filter) : nil
        facts.includesRollups = projects == nil
        let projectScope = projects
        let tokensSQL = "(fresh_input + output + cache_read + cache_creation)"
        let slot = UsageLedgerDashboardFacts.slotSeconds

        // One streaming pass over the detail rows, aggregated here rather
        // than in four `GROUP BY`s: each of those sorted every row in the
        // range through a temp B-tree, which measured ~300 ms for 30 days of
        // a busy ledger. Strings are interned by their bytes, so a row costs
        // a few hash lookups and no allocation.
        var interner = DashboardInterner()
        var slots: [DashboardSlotKey: UsageLedgerDashboardFacts.SlotRow] = [:]
        var projects: [DashboardGroupKey: UsageLedgerDashboardFacts.GroupRow] = [:]
        var models: [DashboardGroupKey: UsageLedgerDashboardFacts.GroupRow] = [:]
        var buckets: [DashboardGroupKey: UsageLedgerDashboardFacts.PromptBucketRow] = [:]
        var detailDays: [DashboardGroupKey: UsageLedgerDashboardFacts.DayRow] = [:]
        var harnessByPair: [Int: Harness?] = [:]
        var speed: [DashboardGroupKey: UsageSpeedSamples] = [:]
        let bucketWidth = UsageLedgerDashboardFacts.promptBucketTokens
        let columns = "ts, tool, harness, model, project, fresh_input, output, cache_read, cache_creation, cost_micros, day"
        let remoteColumns = columns.replacingOccurrences(of: ", day", with: ", viewer_day(ts)")
        func collect(_ statement: OpaquePointer, weighted: Bool, speedOnly: Bool = false) {
            let toolID = interner.id(statement, 1)
            let harnessID = interner.id(statement, 2)
            let pair = toolID &* 4_096 &+ harnessID
            let resolved: Harness?
            if let cached = harnessByPair[pair] {
                resolved = cached
            } else {
                resolved = dashboardHarness(statement, tool: 1, harness: 2)
                harnessByPair[pair] = resolved
            }
            guard let harness = resolved else { return }
            let tokens = dashboardSplit(statement, from: 5)
            func sampleSpeed() {
                guard sqlite3_column_type(statement, 11) != SQLITE_NULL else { return }
                let modelID = interner.nonBlankID(statement, 3, blank: .whitespaceAndNewlines) ?? DashboardInterner.nullID
                let key = DashboardGroupKey(id: Int64(modelID), harness: harness)
                speed[key, default: UsageSpeedSamples()].add(
                    output: tokens.output,
                    durationMs: sqlite3_column_int64(statement, 11),
                    firstTokenMs: sqlite3_column_type(statement, 12) == SQLITE_NULL
                        ? nil : sqlite3_column_int64(statement, 12)
                )
            }
            if speedOnly { return sampleSpeed() }
            let priced = sqlite3_column_type(statement, 9) != SQLITE_NULL
            let cost = priced ? sqlite3_column_int64(statement, 9) : 0
            let requests = weighted ? Int(sqlite3_column_int64(statement, 13)) : 1
            let unpriced = weighted ? Int(sqlite3_column_int64(statement, 14)) : (priced ? 0 : 1)

            let slotStart = (sqlite3_column_int64(statement, 0) / slot) * slot
            let slotKey = DashboardSlotKey(start: slotStart, harness: harness)
            if var row = slots[slotKey] {
                row.requests += requests
                row.tokens += tokens
                row.costMicros += cost
                row.unpriced += unpriced
                slots[slotKey] = row
            } else {
                slots[slotKey] = UsageLedgerDashboardFacts.SlotRow(
                    start: slotStart, harness: harness, requests: requests, tokens: tokens, costMicros: cost, unpriced: unpriced
                )
            }

            // Days by the row's own `day` key — what `summary` and `trend`
            // read — so the page's daily totals match theirs exactly, even
            // for a row ingested in another time zone.
            let dayID = interner.id(statement, 10)
            let dayKey = DashboardGroupKey(id: Int64(dayID), harness: harness)
            if var row = detailDays[dayKey] {
                row.requests += requests
                row.tokens += tokens
                row.costMicros += cost
                row.unpriced += unpriced
                detailDays[dayKey] = row
            } else if let day = interner.text(dayID) {
                detailDays[dayKey] = UsageLedgerDashboardFacts.DayRow(
                    day: day, harness: harness, requests: requests, tokens: tokens, costMicros: cost, unpriced: unpriced
                )
            }

            func add(
                _ table: inout [DashboardGroupKey: UsageLedgerDashboardFacts.GroupRow],
                column: Int32,
                blank: DashboardInterner.Blank
            ) {
                guard let id = interner.nonBlankID(statement, column, blank: blank) else { return }
                let key = DashboardGroupKey(id: Int64(id), harness: harness)
                if var row = table[key] {
                    row.requests += requests
                    row.tokens += tokens.total
                    row.costMicros += cost
                    row.unpriced += unpriced
                    table[key] = row
                } else if let text = interner.text(id) {
                    table[key] = UsageLedgerDashboardFacts.GroupRow(
                        key: text, harness: harness, requests: requests, tokens: tokens.total, costMicros: cost, unpriced: unpriced
                    )
                }
            }
            // The same blank rules as `projectStats` (SQL `TRIM`, spaces) and
            // `modelStats` (whitespace and newlines).
            add(&projects, column: 4, blank: .spaces)
            add(&models, column: 3, blank: .whitespaceAndNewlines)

            // Request timing, kept as raw samples per (model, harness) so the
            // page can take medians after its harness chips narrow the rows.
            // A blank model is grouped under id 0 and only counts per harness.
            sampleSpeed()

            let prompt = weighted ? sqlite3_column_int64(statement, 15) : tokens.prompt
            if prompt > 0 {
                let key = DashboardGroupKey(id: prompt / bucketWidth, harness: harness)
                if var row = buckets[key] {
                    row.requests += requests
                    row.maxPrompt = max(row.maxPrompt, prompt)
                    buckets[key] = row
                } else {
                    buckets[key] = UsageLedgerDashboardFacts.PromptBucketRow(
                        harness: harness, bucket: prompt / bucketWidth, requests: requests, maxPrompt: prompt
                    )
                }
            }
        }

        if includesLocal(filter.devices) {
            try forEachDashboardRow("""
                SELECT \(columns), duration_ms, first_token_ms FROM usage_events WHERE \(detail.sql)
                """, detail.bindings) { collect($0, weighted: false) }
        }
        let peers = selectedPeers(filter.devices)
        // While this Mac publishes, its totals come from the synchronized
        // index below, which has no timing. Its speed samples are still the
        // requests it measured itself, read here and counted nowhere else.
        if !includesLocal(filter.devices), let attachment = syncAttachment, attachment.published,
           peers.contains(attachment.localDevice) {
            try forEachDashboardRow("""
                SELECT \(columns), duration_ms, first_token_ms FROM main.usage_events
                WHERE \(detail.sql) AND duration_ms IS NOT NULL
                """, detail.bindings) { collect($0, weighted: false, speedOnly: true) }
        }
        if !peers.isEmpty {
            let lower = Int64(filter.range.start.timeIntervalSince1970.rounded(.down))
            let upper = Int64(filter.range.end.timeIntervalSince1970.rounded(.up))
            let firstFull = ((lower + slot - 1) / slot) * slot
            let afterFull = (upper / slot) * slot
            let bounds: [Binding] = [.integer(firstFull), .integer(afterFull)]
            let peerList = peers.map { "'\($0)'" }.joined(separator: ",")
            let remote = "(SELECT * FROM device_usage.usage_remote_events WHERE winner=1 AND device IN (\(peerList)))"
            if firstFull < afterFull {
                try forEachDashboardRow("""
                    SELECT \(remoteColumns),NULL,NULL,requests,unpriced,max_prompt
                    FROM device_usage.usage_remote_slots
                    WHERE \(detail.sql) AND device IN (\(peerList)) AND ts>=? AND ts<?
                    """, detail.bindings + bounds) { collect($0, weighted: true) }
                try forEachDashboardRow("""
                    SELECT \(remoteColumns),NULL,NULL FROM \(remote)
                    WHERE \(detail.sql) AND (ts<? OR ts>=?)
                    """, detail.bindings + bounds) { collect($0, weighted: false) }
            } else {
                try forEachDashboardRow("""
                    SELECT \(remoteColumns),NULL,NULL FROM \(remote) WHERE \(detail.sql)
                    """, detail.bindings) { collect($0, weighted: false) }
            }
        }
        facts.slots = Array(slots.values)
        facts.days = Array(detailDays.values)
        facts.projects = Array(projects.values)
        facts.models = Array(models.values)
        facts.promptBuckets = Array(buckets.values)
        facts.speedSamples = speed.map { key, samples in
            UsageLedgerDashboardFacts.SpeedSampleRow(
                harness: key.harness,
                model: interner.text(Int(key.id)),
                samples: samples
            )
        }

        if let rollup {
            try forEachDashboardRow(
                """
                SELECT day, tool, harness, COALESCE(SUM(requests), 0),
                       COALESCE(SUM(fresh_input), 0), COALESCE(SUM(output), 0),
                       COALESCE(SUM(cache_read), 0), COALESCE(SUM(cache_creation), 0),
                       COALESCE(SUM(cost_micros), 0), COALESCE(SUM(unpriced), 0)
                  FROM \(rollupTable(filter.devices)) WHERE \(rollup.sql)
                 GROUP BY 1, 2, 3
                """,
                rollup.bindings
            ) { statement in
                guard let day = columnText(statement, 0),
                      let harness = dashboardHarness(statement, tool: 1, harness: 2)
                else { return }
                facts.days.append(UsageLedgerDashboardFacts.DayRow(
                    day: day,
                    harness: harness,
                    requests: Int(sqlite3_column_int64(statement, 3)),
                    tokens: dashboardSplit(statement, from: 4),
                    costMicros: sqlite3_column_int64(statement, 8),
                    unpriced: Int(sqlite3_column_int64(statement, 9))
                ))
            }
        }

        if let rollup {
            try forEachDashboardRow(
                """
                SELECT model, tool, harness, COALESCE(SUM(requests), 0), COALESCE(SUM(\(tokensSQL)), 0),
                       COALESCE(SUM(cost_micros), 0), COALESCE(SUM(unpriced), 0)
                  FROM \(rollupTable(filter.devices)) WHERE \(rollup.sql)
                 GROUP BY 1, 2, 3
                """,
                rollup.bindings
            ) { statement in
                guard let key = columnText(statement, 0),
                      !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let harness = dashboardHarness(statement, tool: 1, harness: 2)
                else { return }
                facts.models.append(dashboardGroup(statement, key: key, harness: harness))
            }
        }

        if projectScope == nil, let authoritative = try authorityDays(filter, preparedAdoption) {
            facts.usesAuthoritativeDays = true
            var detailCounts: [String: [ToolType: (requests: Int, unpriced: Int)]] = [:]
            for row in facts.days {
                let tool = row.harness.ledgerTool
                let old = detailCounts[row.day]?[tool] ?? (0, 0)
                detailCounts[row.day, default: [:]][tool] = (old.requests + row.requests, old.unpriced + row.unpriced)
            }
            facts.days = []
            facts.models = []
            for row in authoritative {
                guard let harness = Harness.defaultHarness(for: row.tool) else { continue }
                let evidence = detailCounts[row.day]?.removeValue(forKey: row.tool)
                facts.days.append(.init(day: row.day, harness: harness, requests: evidence?.requests ?? 0,
                                        tokens: .init(unattributed: row.tokens), costMicros: row.micros,
                                        unpriced: evidence?.unpriced ?? 0))
                for model in row.models {
                    facts.models.append(.init(key: model.name, harness: harness, requests: 0,
                                              tokens: model.tokens, costMicros: model.micros, unpriced: 0))
                }
            }
        }

        // Failed requests: never in a total above, counted on their own.
        // Detail rows can be listed one by one; a folded day keeps a count.
        var failedFilter = filter
        failedFilter.statuses = [.failed]
        let failedDetail = dashboardDetailPredicate(failedFilter, projects: projectScope, listing: true)
        var failed: [Harness: UsageLedgerDashboardFacts.FailedRow] = [:]
        try forEachDashboardRow(
            "SELECT tool, harness, COUNT(*) FROM \(detailTable(filter.devices)) WHERE \(failedDetail.sql) GROUP BY 1, 2",
            failedDetail.bindings
        ) { statement in
            guard let harness = dashboardHarness(statement, tool: 0, harness: 1) else { return }
            failed[harness, default: .init(harness: harness)].listed += Int(sqlite3_column_int64(statement, 2))
        }
        var foldedFilter = filter
        foldedFilter.statuses = nil
        if projectScope == nil, let folded = rollupPredicate(foldedFilter, keepingFailedOnlyDays: true) {
            try forEachDashboardRow(
                """
                SELECT tool, harness, COALESCE(SUM(failed), 0) FROM \(rollupTable(filter.devices))
                 WHERE \(folded.sql) AND failed > 0 GROUP BY 1, 2
                """,
                folded.bindings
            ) { statement in
                guard let harness = dashboardHarness(statement, tool: 0, harness: 1) else { return }
                failed[harness, default: .init(harness: harness)].folded += Int(sqlite3_column_int64(statement, 2))
            }
        }
        facts.failed = failed.values.sorted { $0.harness.rawValue < $1.harness.rawValue }

        // The newest floor across tools: past it every tool still has detail.
        facts.detailFloorDay = try scalarText(
            """
            SELECT MAX(value) FROM ledger_meta WHERE key LIKE ?
              AND (key<>? OR EXISTS(SELECT 1 FROM usage_daily_rollups WHERE \(CursorCloud.rows)))
            """,
            [.text(Self.floorKeyPrefix + "%"), .text(CursorCloud.floorKey)]
        )
        return facts
    }

    /// Session ids with at least one detail row inside `filter` (and
    /// `project`). The caller joins these against `dashboardSessionTotals`.
    public func dashboardSessionIDs(_ filter: UsageQueryFilter, projects: [String]? = nil) throws -> Set<String> {
        guard includesLocal(filter.devices) else { return [] }
        let detail = dashboardDetailPredicate(filter, projects: projects)
        var ids: Set<String> = []
        try forEachDashboardRow(
            "SELECT DISTINCT session_id FROM usage_events WHERE \(detail.sql) AND session_id IS NOT NULL",
            detail.bindings
        ) { statement in
            if let id = columnText(statement, 0) { ids.insert(id) }
        }
        return ids
    }

    func syncSessionTokenTotals(since: Date) throws -> [String: Int64] {
        var tokens: [String: Int64] = [:]
        try forEachDashboardRow("""
            SELECT COALESCE(native_session_id, session_id), tool, harness,
                   SUM(fresh_input + output + cache_read + cache_creation)
            FROM usage_events WHERE ts>=? AND COALESCE(native_session_id, session_id) IS NOT NULL
              AND \(Self.succeededOrUnknownSQL)
            GROUP BY 1, 2, 3
            """, [.integer(Int64(since.timeIntervalSince1970))]) { statement in
            guard let id = columnText(statement, 0), let harness = dashboardHarness(statement, tool: 1, harness: 2) else { return }
            let key = "\(harness.rawValue):\(id)"
            let (total, overflow) = tokens[key, default: 0].addingReportingOverflow(sqlite3_column_int64(statement, 3))
            if !overflow { tokens[key] = total }
        }
        return tokens
    }

    /// Whole-session totals for every session id the detail rows carry
    /// (Claude Code, Grok Build, AntiGravity, Devin, Muse Code, Mistral
    /// Vibe; Codex and Cursor rows have none). Depends only on the ledger's
    /// content, so callers cache it against `contentRevision()`.
    public func dashboardSessionTotals() throws -> [UsageLedgerDashboardFacts.SessionRow] {
        let promptSQL = "(fresh_input + cache_read + cache_creation)"
        let activity = UsageLedgerDashboardFacts.sessionActivitySlotSeconds
        var rows: [String: UsageLedgerDashboardFacts.SessionRow] = [:]
        func key(_ id: String, _ harness: Harness) -> String { harness.rawValue + "|" + id }

        try forEachDashboardRow(
            """
            SELECT session_id, tool, harness, COUNT(*), MIN(ts), MAX(ts),
                   COALESCE(SUM(fresh_input), 0), COALESCE(SUM(output), 0),
                   COALESCE(SUM(cache_read), 0), COALESCE(SUM(cache_creation), 0),
                   COALESCE(SUM(cost_micros), 0),
                   COALESCE(SUM(CASE WHEN cost_micros IS NULL THEN 1 ELSE 0 END), 0),
                   COALESCE(MAX(\(promptSQL)), 0), COUNT(DISTINCT ts / \(activity)), MAX(project)
              FROM usage_events WHERE session_id IS NOT NULL AND \(Self.succeededOrUnknownSQL)
             GROUP BY 1, 2, 3
            """,
            []
        ) { statement in
            guard let id = columnText(statement, 0),
                  let harness = dashboardHarness(statement, tool: 1, harness: 2)
            else { return }
            let row = UsageLedgerDashboardFacts.SessionRow(
                sessionID: id,
                harness: harness,
                requests: Int(sqlite3_column_int64(statement, 3)),
                firstAt: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 4))),
                lastAt: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 5))),
                tokens: dashboardSplit(statement, from: 6),
                costMicros: sqlite3_column_int64(statement, 10),
                unpriced: Int(sqlite3_column_int64(statement, 11)),
                firstPrompt: nil,
                maxPrompt: sqlite3_column_int64(statement, 12),
                activeSlots: Int(sqlite3_column_int64(statement, 13)),
                model: nil,
                project: columnText(statement, 14)
            )
            if var existing = rows[key(id, harness)] {
                // Two tools reporting one harness under one id: fold them.
                existing.requests += row.requests
                existing.firstAt = min(existing.firstAt, row.firstAt)
                existing.lastAt = max(existing.lastAt, row.lastAt)
                existing.tokens += row.tokens
                existing.costMicros += row.costMicros
                existing.unpriced += row.unpriced
                existing.maxPrompt = max(existing.maxPrompt, row.maxPrompt)
                existing.activeSlots += row.activeSlots
                rows[key(id, harness)] = existing
            } else {
                rows[key(id, harness)] = row
            }
        }

        // SQLite returns a bare column from the row that produced a lone
        // MIN(): the first main-thread request's prompt, without a window.
        try forEachDashboardRow(
            """
            SELECT session_id, tool, harness, MIN(ts * 1000000 + (id % 1000000)), \(promptSQL)
              FROM usage_events
             WHERE session_id IS NOT NULL AND COALESCE(is_sidechain, 0) = 0 AND \(promptSQL) > 0
             GROUP BY 1, 2, 3
            """,
            []
        ) { statement in
            guard let id = columnText(statement, 0),
                  let harness = dashboardHarness(statement, tool: 1, harness: 2)
            else { return }
            rows[key(id, harness)]?.firstPrompt = sqlite3_column_int64(statement, 4)
        }

        var modelCounts: [String: (model: String, count: Int64)] = [:]
        try forEachDashboardRow(
            """
            SELECT session_id, tool, harness, model, COUNT(*)
              FROM usage_events
             WHERE session_id IS NOT NULL AND TRIM(model) <> '' AND \(Self.succeededOrUnknownSQL)
             GROUP BY 1, 2, 3, 4
            """,
            []
        ) { statement in
            guard let id = columnText(statement, 0),
                  let harness = dashboardHarness(statement, tool: 1, harness: 2),
                  let model = columnText(statement, 3)
            else { return }
            let count = sqlite3_column_int64(statement, 4)
            let rowKey = key(id, harness)
            if let current = modelCounts[rowKey],
               current.count > count || (current.count == count && current.model < model) {
                return
            }
            modelCounts[rowKey] = (model, count)
        }
        for (rowKey, entry) in modelCounts { rows[rowKey]?.model = entry.model }
        return Array(rows.values)
    }

    /// One session's detail rows, per model: what the Sessions page's
    /// masthead shows for a harness the turn view cannot read (AntiGravity),
    /// on the same rows — the same resolved model names and prices — as the
    /// Usage page. Empty when the scan has not reached the session, or its
    /// rows have aged past the detail floor.
    public func sessionModelUsage(tool: ToolType, sessionID: String) throws -> [UsageLedgerSessionModelUsage] {
        var out: [UsageLedgerSessionModelUsage] = []
        try forEachDashboardRow(
            """
            SELECT model, COUNT(*), MIN(ts), MAX(ts),
                   COALESCE(SUM(fresh_input), 0), COALESCE(SUM(output), 0),
                   COALESCE(SUM(cache_read), 0), COALESCE(SUM(cache_creation), 0),
                   COALESCE(SUM(cost_micros), 0),
                   COALESCE(SUM(CASE WHEN cost_micros IS NULL THEN 1 ELSE 0 END), 0)
              FROM usage_events
             WHERE tool = ? AND session_id = ? AND \(Self.succeededOrUnknownSQL)
             GROUP BY model
             ORDER BY MIN(ts), model
            """,
            [.text(tool.rawValue), .text(sessionID)]
        ) { statement in
            guard let model = columnText(statement, 0) else { return }
            out.append(UsageLedgerSessionModelUsage(
                model: model,
                requests: Int(sqlite3_column_int64(statement, 1)),
                firstAt: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 2))),
                lastAt: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 3))),
                tokens: dashboardSplit(statement, from: 4),
                costMicros: sqlite3_column_int64(statement, 8),
                unpriced: Int(sqlite3_column_int64(statement, 9))
            ))
        }
        return out
    }

    // MARK: Plumbing

    /// `detailPredicate` narrowed to the rows whose `project` is one of
    /// `projects` — every raw spelling the ledger holds for one project
    /// (a worktree, a trailing slash), which the caller has already folded
    /// together with `UsageProjectIdentity.normalizedPath`. An empty list
    /// matches nothing.
    private func dashboardDetailPredicate(
        _ filter: UsageQueryFilter, projects: [String]?, listing: Bool = false
    ) -> Predicate {
        let detail = detailPredicate(filter, listing: listing)
        guard let projects else { return detail }
        guard !projects.isEmpty else { return Predicate(sql: "0", bindings: []) }
        return Predicate(
            sql: detail.sql + " AND project IN (\(placeholders(projects.count)))",
            bindings: detail.bindings + projects.map { .text($0) }
        )
    }

    private func forEachDashboardRow(
        _ sql: String,
        _ bindings: [Binding],
        _ body: (OpaquePointer) -> Void
    ) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bindAll(bindings, to: statement)
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return }
            guard step == SQLITE_ROW else { throw UsageLedgerError.statement }
            body(statement)
        }
    }

    /// The row's harness, or its tool's default for a row (or a rollup's
    /// empty-string key) written before the dimension existed.
    private func dashboardHarness(_ statement: OpaquePointer, tool: Int32, harness: Int32) -> Harness? {
        if let raw = columnText(statement, harness), let value = Harness(rawValue: raw) { return value }
        guard let rawTool = columnText(statement, tool), let toolType = ToolType(rawValue: rawTool) else { return nil }
        return Harness.defaultHarness(for: toolType)
    }

    private func dashboardSplit(_ statement: OpaquePointer, from offset: Int32) -> UsageTokenSplit {
        UsageTokenSplit(
            input: sqlite3_column_int64(statement, offset),
            output: sqlite3_column_int64(statement, offset + 1),
            cacheRead: sqlite3_column_int64(statement, offset + 2),
            cacheWrite: sqlite3_column_int64(statement, offset + 3)
        )
    }

    private func dashboardGroup(_ statement: OpaquePointer, key: String, harness: Harness) -> UsageLedgerDashboardFacts.GroupRow {
        UsageLedgerDashboardFacts.GroupRow(
            key: key,
            harness: harness,
            requests: Int(sqlite3_column_int64(statement, 3)),
            tokens: sqlite3_column_int64(statement, 4),
            costMicros: sqlite3_column_int64(statement, 5),
            unpriced: Int(sqlite3_column_int64(statement, 6))
        )
    }
}

private struct DashboardSlotKey: Hashable {
    let start: Int64
    let harness: Harness
}

private struct DashboardGroupKey: Hashable {
    let id: Int64
    let harness: Harness
}

/// Interns a text column's bytes into small integers without building a
/// Swift `String` per row: a 64-bit FNV-1a hash of the bytes, confirmed by a
/// byte comparison, picks the id. Columns here are low-cardinality (tool,
/// harness, model, project), so the table stays tiny.
private struct DashboardInterner {
    private var buckets: [UInt64: [(bytes: [UInt8], id: Int)]] = [:]
    private var texts: [String] = []
    private var blankSpaces: Set<Int> = []
    private var blankWhitespace: Set<Int> = []

    enum Blank {
        /// SQL `TRIM`: spaces only.
        case spaces
        /// `CharacterSet.whitespacesAndNewlines`.
        case whitespaceAndNewlines
    }
    /// Id for SQL NULL.
    static let nullID = 0

    init() {
        texts.append("")
        blankSpaces.insert(Self.nullID)
        blankWhitespace.insert(Self.nullID)
    }

    mutating func id(_ statement: OpaquePointer, _ column: Int32) -> Int {
        guard let raw = sqlite3_column_text(statement, column) else { return Self.nullID }
        let count = Int(sqlite3_column_bytes(statement, column))
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for index in 0..<count {
            hash = (hash ^ UInt64(raw[index])) &* 0x0000_0100_0000_01b3
        }
        if let chain = buckets[hash] {
            for entry in chain where entry.bytes.count == count
                && entry.bytes.withUnsafeBufferPointer({ memcmp($0.baseAddress, raw, count) == 0 }) {
                return entry.id
            }
        }
        let bytes = Array(UnsafeBufferPointer(start: raw, count: count))
        let text = String(decoding: bytes, as: UTF8.self)
        let id = texts.count
        texts.append(text)
        if text.trimmingCharacters(in: CharacterSet(charactersIn: " ")).isEmpty { blankSpaces.insert(id) }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { blankWhitespace.insert(id) }
        buckets[hash, default: []].append((bytes, id))
        return id
    }

    /// The id, or `nil` for NULL or a blank string.
    mutating func nonBlankID(_ statement: OpaquePointer, _ column: Int32, blank: Blank) -> Int? {
        let value = id(statement, column)
        switch blank {
        case .spaces: return blankSpaces.contains(value) ? nil : value
        case .whitespaceAndNewlines: return blankWhitespace.contains(value) ? nil : value
        }
    }

    func text(_ id: Int) -> String? {
        id > 0 && id < texts.count ? texts[id] : nil
    }
}

// The account stream has no proven mapping to a desktop generation.
// Reserve (cursor, grokBuild) for this local-only fallback, including after
// folding. Ordinary Cursor rows use the cursor or grokBot harness.
extension UsageEventLedger {
    // This reserved pair survives aggregation even when source_key is gone.
    // Keep billing and harness filters independent of file ingestion evidence.
    private enum CursorCloud {
        static let tool = ToolType.cursor
        static let harness = Harness.grokBuild
        static let rows = "(tool='\(tool.rawValue)' AND COALESCE(harness,'')='\(harness.rawValue)')"
        static let floorKey = UsageEventLedger.floorKeyPrefix + "cursor_cloud"
    }

    private static let excludeCloud = "AND NOT \(CursorCloud.rows)"

    func cloudWindow(account: String, now: Date, retentionDays: Int, span: Int64 = 30 * 86400) throws -> CursorCloudWindow {
        let saved = try scalarText("SELECT value FROM ledger_meta WHERE key=?", [.text("cloud:" + account)])
        return CursorCloudWindow(account: account, now: now, retentionDays: retentionDays,
                                 saved: saved, generation: cloudGeneration, span: span)
    }

    private func displaceCloud(day: String, legacy: Bool, desktop: Bool) throws {
        let dates = desktop ? "day BETWEEN date(?1,'-1 day') AND date(?1,'+1 day')" : "day=?1"
        // The legacy account feed can include hosted products. A local stop
        // or CLI event competes only with the editor product.
        let scope = legacy ? dates : "\(dates) AND source_key LIKE 'cursor-cloud-v1-cursor-%'"
        let binding = [Binding.text(day)]
        let sources = try dayColumn("SELECT DISTINCT source_key FROM cursor_cloud_ids WHERE \(scope)", binding)
        guard !sources.isEmpty else { return }
        try run("DELETE FROM usage_events WHERE \(CursorCloud.rows) AND \(scope)", binding)
        try applyFoldedShares([:], tool: .cursor, sources: sources, retainedDay: "")
        try run("DELETE FROM cursor_cloud_ids WHERE \(scope)", binding)
    }

    func commitCloud(_ events: [CursorCloudEvent], window: CursorCloudWindow) throws -> Int {
        guard window.generation == cloudGeneration else { throw CancellationError() }
        let floor = try scalarText("SELECT value FROM ledger_meta WHERE key=?", [.text(CursorCloud.floorKey)]) ?? ""
        let groups = Dictionary(grouping: events) { dayString(for: $0.date) }
        var count = 0
        try execute("BEGIN IMMEDIATE")
        do {
            for (day, rows) in groups {
                let existing = try dayColumn("""
                    SELECT tool FROM usage_events WHERE day=?1 AND tool IN ('grok','cursor')
                        \(Self.excludeCloud) AND COALESCE(status,'')!='failed'
                    UNION SELECT tool FROM usage_daily_rollups WHERE day=?1 AND tool IN ('grok','cursor')
                        \(Self.excludeCloud) AND requests>0
                    UNION SELECT 'grok' FROM grok_desktop_receipts
                        WHERE day BETWEEN date(?1,'-1 day') AND date(?1,'+1 day')
                    """, [.text(day)])
                guard !existing.contains("cursor") else { continue }
                for row in rows {
                    try Task.checkCancellation()
                    if row.product == "cursor" && existing.contains("grok") { continue }
                    let source = "cursor-cloud-v1-\(row.product)-\(day)"
                    try run("INSERT OR IGNORE INTO cursor_cloud_ids VALUES(?,?,?)",
                            [.text(row.key), .text(day), .text(source)])
                    guard sqlite3_changes(database) > 0 else { continue }
                    // Contracted price is not a verified API cost. Keep the row unpriced.
                    try run("""
                        INSERT INTO usage_events(tool,harness,day,model,fresh_input,output,cache_read,cache_creation,
                                                 ts,source_key,dedupe_key)
                        VALUES('\(CursorCloud.tool.rawValue)','\(CursorCloud.harness.rawValue)',?,?,?,?,?,?,?,?,?)
                        """, [.text(day), .text(row.model), .integer(row.input), .integer(row.output),
                              .integer(row.read), .integer(row.write), .integer(Int64(row.date.timeIntervalSince1970)),
                              .text(source), .text(row.key)])
                    count += 1
                }
            }
            // Late history below the detail floor must be folded immediately.
            // Keep the product share so a later stop can withdraw just Cursor.
            if count > 0 && !floor.isEmpty {
                let scope = "\(CursorCloud.rows) AND day<=?"
                try run(Self.rollupSQL(scope), [.text(floor)])
                try run(Self.sourceShareFoldSQL(scope), [.text(floor)])
                try run("DELETE FROM usage_events WHERE \(scope)", [.text(floor)])
            }
            try run("INSERT OR REPLACE INTO ledger_meta(key,value) VALUES(?,?)",
                    [.text("cloud:" + window.account), .text("\(window.lower),\(window.upper)")])
            try Task.checkCancellation()
            try execute("COMMIT")
            if count > 0 { contentRevisionValue &+= 1 }
            return count
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}
