import Foundation
import SQLite3

public actor RemoteUsageLedger {
    private var database: OpaquePointer?
    nonisolated let location: URL
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(url: URL? = nil, readOnly: Bool = false) throws {
        if url == nil, !readOnly {
            try VibeBarLocalStore.ensureBaseDirectory()
        }
        location = url ?? VibeBarLocalStore.remoteUsageLedgerURL
        let access = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        var handle: OpaquePointer?
        guard sqlite3_open_v2(
            location.path,
            &handle,
            access | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK, let handle
        else {
            if handle != nil { sqlite3_close_v2(handle) }
            throw RemoteSyncError.invalidConfiguration
        }
        sqlite3_busy_timeout(handle, 5_000)
        do {
            if !readOnly { try Self.initialize(handle) }
            database = handle
        } catch {
            sqlite3_close_v2(handle)
            throw error
        }
    }

    deinit {
        if let database { sqlite3_close_v2(database) }
    }

    private static func initialize(_ database: OpaquePointer) throws {
        let sql = """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=FULL;
            PRAGMA foreign_keys=ON;
            CREATE TABLE IF NOT EXISTS remote_machines (
                workspace_id TEXT NOT NULL,
                producer_id TEXT NOT NULL,
                alias TEXT NOT NULL,
                platform TEXT NOT NULL,
                timezone TEXT NOT NULL,
                probe_version TEXT NOT NULL,
                last_seen_at INTEGER NOT NULL,
                last_scan_at INTEGER NOT NULL,
                last_sequence INTEGER NOT NULL,
                source_status_json TEXT NOT NULL,
                PRIMARY KEY(workspace_id, producer_id)
            );
            CREATE TABLE IF NOT EXISTS remote_source_generations (
                workspace_id TEXT NOT NULL,
                producer_id TEXT NOT NULL,
                source_key TEXT NOT NULL,
                generation INTEGER NOT NULL,
                tool TEXT NOT NULL,
                observed_at INTEGER NOT NULL,
                PRIMARY KEY(workspace_id, producer_id, source_key)
            );
            CREATE TABLE IF NOT EXISTS remote_usage_facts (
                workspace_id TEXT NOT NULL,
                producer_id TEXT NOT NULL,
                event_key TEXT NOT NULL,
                source_key TEXT NOT NULL,
                source_generation INTEGER NOT NULL,
                tool TEXT NOT NULL,
                occurred_at INTEGER NOT NULL,
                observed_at INTEGER NOT NULL,
                model TEXT,
                input_tokens INTEGER NOT NULL,
                output_tokens INTEGER NOT NULL,
                cache_read_tokens INTEGER NOT NULL,
                cache_creation_tokens INTEGER NOT NULL,
                reasoning_tokens INTEGER NOT NULL,
                tool_tokens INTEGER NOT NULL,
                total_only_tokens INTEGER,
                request_count INTEGER NOT NULL,
                service_tier TEXT,
                accounting TEXT NOT NULL,
                parser_version INTEGER NOT NULL,
                PRIMARY KEY(workspace_id, producer_id, event_key)
            );
            CREATE INDEX IF NOT EXISTS remote_usage_time_idx
                ON remote_usage_facts(workspace_id, producer_id, occurred_at);
            CREATE TABLE IF NOT EXISTS remote_imported_batches (
                workspace_id TEXT NOT NULL,
                producer_id TEXT NOT NULL,
                sequence INTEGER NOT NULL,
                imported_at INTEGER NOT NULL,
                PRIMARY KEY(workspace_id, producer_id, sequence)
            );
            CREATE TABLE IF NOT EXISTS remote_forwarding_revision (
                id INTEGER PRIMARY KEY CHECK(id = 1), revision INTEGER NOT NULL
            );
            INSERT OR IGNORE INTO remote_forwarding_revision VALUES (1, 0);
            CREATE TABLE IF NOT EXISTS remote_forwarding_dirty (
                workspace TEXT NOT NULL, producer TEXT NOT NULL, tool TEXT NOT NULL,
                hour INTEGER NOT NULL, revision INTEGER NOT NULL,
                PRIMARY KEY(workspace, producer, tool, hour)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS remote_forwarding_moves (
                workspace TEXT NOT NULL, producer TEXT NOT NULL,
                first_hour INTEGER NOT NULL, second_hour INTEGER NOT NULL,
                PRIMARY KEY(workspace, producer, first_hour, second_hour)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS remote_forwarding_producer_revision (
                workspace TEXT NOT NULL, producer TEXT NOT NULL, revision INTEGER NOT NULL,
                PRIMARY KEY(workspace,producer)
            ) WITHOUT ROWID;
            BEGIN IMMEDIATE;
            DROP TRIGGER IF EXISTS remote_forwarding_insert;
            DROP TRIGGER IF EXISTS remote_forwarding_update;
            CREATE TRIGGER IF NOT EXISTS remote_forwarding_batch
            AFTER INSERT ON remote_imported_batches BEGIN
                UPDATE remote_forwarding_revision SET revision=revision+1 WHERE id=1;
                INSERT INTO remote_forwarding_producer_revision
                VALUES (NEW.workspace_id,NEW.producer_id,(SELECT revision FROM remote_forwarding_revision WHERE id=1))
                ON CONFLICT(workspace,producer) DO UPDATE SET revision=excluded.revision;
            END;
            CREATE TRIGGER IF NOT EXISTS remote_forwarding_insert
            AFTER INSERT ON remote_usage_facts BEGIN
                UPDATE remote_forwarding_revision SET revision=revision+1 WHERE id=1;
                INSERT INTO remote_forwarding_producer_revision
                VALUES (NEW.workspace_id,NEW.producer_id,(SELECT revision FROM remote_forwarding_revision WHERE id=1))
                ON CONFLICT(workspace,producer) DO UPDATE SET revision=excluded.revision;
                INSERT INTO remote_forwarding_dirty
                VALUES (NEW.workspace_id, NEW.producer_id, NEW.tool,
                        NEW.occurred_at - ((NEW.occurred_at % 3600 + 3600) % 3600),
                        (SELECT revision FROM remote_forwarding_revision WHERE id=1))
                ON CONFLICT(workspace, producer, tool, hour) DO UPDATE SET revision=excluded.revision;
            END;
            CREATE TRIGGER IF NOT EXISTS remote_forwarding_update
            AFTER UPDATE ON remote_usage_facts BEGIN
                UPDATE remote_forwarding_revision SET revision=revision+1 WHERE id=1;
                INSERT INTO remote_forwarding_producer_revision
                VALUES (NEW.workspace_id,NEW.producer_id,(SELECT revision FROM remote_forwarding_revision WHERE id=1))
                ON CONFLICT(workspace,producer) DO UPDATE SET revision=excluded.revision;
                INSERT INTO remote_forwarding_dirty
                VALUES (OLD.workspace_id, OLD.producer_id, OLD.tool,
                        OLD.occurred_at - ((OLD.occurred_at % 3600 + 3600) % 3600),
                        (SELECT revision FROM remote_forwarding_revision WHERE id=1))
                ON CONFLICT(workspace, producer, tool, hour) DO UPDATE SET revision=excluded.revision;
                INSERT INTO remote_forwarding_dirty
                VALUES (NEW.workspace_id, NEW.producer_id, NEW.tool,
                        NEW.occurred_at - ((NEW.occurred_at % 3600 + 3600) % 3600),
                        (SELECT revision FROM remote_forwarding_revision WHERE id=1))
                ON CONFLICT(workspace, producer, tool, hour) DO UPDATE SET revision=excluded.revision;
                INSERT OR IGNORE INTO remote_forwarding_moves
                SELECT NEW.workspace_id,NEW.producer_id,MIN(old_hour,new_hour),MAX(old_hour,new_hour)
                FROM (
                    SELECT OLD.occurred_at - ((OLD.occurred_at % 3600 + 3600) % 3600) AS old_hour,
                           NEW.occurred_at - ((NEW.occurred_at % 3600 + 3600) % 3600) AS new_hour
                ) WHERE old_hour <> new_hour;
            END;
            COMMIT;
            CREATE TABLE IF NOT EXISTS remote_sync_state (
                workspace_id TEXT PRIMARY KEY,
                relay_cursor TEXT,
                last_sync_at INTEGER,
                last_error_code TEXT,
                core_device_id TEXT
            );
            """
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw RemoteSyncError.invalidConfiguration
        }
        try migrateSyncStateCoreDevice(database)
    }

    /// The relay cursor is HMAC-bound to the consuming device, so a cursor
    /// stored by a previous Core (same workspace, different `core_device_id`)
    /// is rejected by the Relay if replayed. `core_device_id` records which
    /// Core minted the stored cursor; `relayCursor(workspaceID:coreDeviceID:)`
    /// drops any cursor that does not belong to the current Core. Databases
    /// created before this column exists must gain it without losing data, so
    /// add it idempotently: brand-new DBs already have it from the CREATE
    /// above (skip), pre-migration DBs get it as NULL (self-heals on the next
    /// sync, no re-join needed).
    private static func migrateSyncStateCoreDevice(_ database: OpaquePointer) throws {
        guard !columnExists(database, table: "remote_sync_state", column: "core_device_id") else {
            return
        }
        guard sqlite3_exec(
            database,
            "ALTER TABLE remote_sync_state ADD COLUMN core_device_id TEXT",
            nil, nil, nil
        ) == SQLITE_OK else {
            throw RemoteSyncError.invalidConfiguration
        }
    }

    /// Whether `table` already has `column`, via `PRAGMA table_info`. Both
    /// arguments are fixed internal identifiers, never user input.
    private static func columnExists(
        _ database: OpaquePointer,
        table: String,
        column: String
    ) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "PRAGMA table_info(\(table))",
            -1, &statement, nil
        ) == SQLITE_OK, let statement else { return false }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if let raw = sqlite3_column_text(statement, 1),
               String(cString: raw) == column {
                return true
            }
        }
        return false
    }

    @discardableResult
    func importBatch(
        _ payload: RemoteIngestPayload,
        sequence: Int64,
        receivedAt: Date
    ) throws -> Bool {
        guard payload.schema == 1 else { throw RemoteSyncError.invalidPayload }
        let workspace = payload.workspaceID.uuidString.lowercased()
        let producer = payload.producerID.uuidString.lowercased()
        try execute("BEGIN IMMEDIATE")
        do {
            if try scalarInt64(
                """
                SELECT 1 FROM remote_imported_batches
                WHERE workspace_id = ? AND producer_id = ? AND sequence = ?
                """,
                [.text(workspace), .text(producer), .integer(sequence)]
            ) != nil {
                try execute("COMMIT")
                return false
            }
            let watermark = try scalarInt64(
                """
                SELECT last_sequence FROM remote_machines
                WHERE workspace_id = ? AND producer_id = ?
                """,
                [.text(workspace), .text(producer)]
            ) ?? 0
            let expected = watermark + 1
            if sequence != expected {
                if sequence < expected { throw RemoteSyncError.rollback }
                // Adopt-on-first-batch. A Core that joins an already-running
                // workspace — or whose earlier backlog was superseded by a Core
                // rotation, or garbage-collected at the Relay — has no way to
                // ever see sequence 1. Refusing to start is a permanent wedge:
                // every later cycle re-reads the same unreachable expectation
                // and reports `sequence_gap` forever. Adopting the first
                // sequence this Core can actually decrypt only means "history
                // before this point is not in this Core's ledger", which is
                // exactly true and already how a freshly enrolled Core behaves.
                //
                // The relaxation applies only while no watermark exists. Once
                // this producer has a recorded position (> 0), a forward jump is
                // a real mid-stream gap and still throws, and a lower sequence
                // still throws `.rollback` above.
                guard watermark == 0 else {
                    throw RemoteSyncError.sequenceGap(expected: expected, received: sequence)
                }
            }
            guard payload.previousSequence == (sequence == 1 ? nil : sequence - 1) else {
                throw RemoteSyncError.sequenceGap(expected: expected, received: sequence)
            }

            for operation in payload.operations {
                guard case let .sourceReset(reset) = operation else { continue }
                let current = try sourceGeneration(
                    workspace: workspace,
                    producer: producer,
                    sourceKey: reset.sourceKey
                )
                guard reset.sourceGeneration > (current ?? 0) else {
                    throw RemoteSyncError.rollback
                }
                try upsertSourceGeneration(
                    workspace: workspace,
                    producer: producer,
                    sourceKey: reset.sourceKey,
                    generation: reset.sourceGeneration,
                    tool: reset.tool,
                    observedAt: try epoch(reset.observedAt)
                )
            }

            for operation in payload.operations {
                guard case let .usage(usage) = operation else { continue }
                let current = try sourceGeneration(
                    workspace: workspace,
                    producer: producer,
                    sourceKey: usage.sourceKey
                ) ?? 1
                guard usage.sourceGeneration == current else {
                    throw usage.sourceGeneration < current
                        ? RemoteSyncError.rollback
                        : RemoteSyncError.invalidPayload
                }
                if try sourceGeneration(
                    workspace: workspace,
                    producer: producer,
                    sourceKey: usage.sourceKey
                ) == nil {
                    try upsertSourceGeneration(
                        workspace: workspace,
                        producer: producer,
                        sourceKey: usage.sourceKey,
                        generation: usage.sourceGeneration,
                        tool: usage.tool,
                        observedAt: try epoch(usage.observedAt)
                    )
                }
                try upsertUsage(workspace: workspace, producer: producer, usage: usage)
            }

            let sourceData = try JSONEncoder.sorted.encode(payload.status.sources)
            guard let sourceJSON = String(data: sourceData, encoding: .utf8) else {
                throw RemoteSyncError.invalidPayload
            }
            try run(
                """
                INSERT INTO remote_machines(
                       workspace_id, producer_id, alias, platform, timezone, probe_version,
                       last_seen_at, last_scan_at, last_sequence, source_status_json
                   ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                   ON CONFLICT(workspace_id, producer_id) DO UPDATE SET
                       alias = excluded.alias,
                       platform = excluded.platform,
                       timezone = excluded.timezone,
                       probe_version = excluded.probe_version,
                       last_seen_at = excluded.last_seen_at,
                       last_scan_at = excluded.last_scan_at,
                       last_sequence = excluded.last_sequence,
                       source_status_json = excluded.source_status_json
                """,
                [
                    .text(workspace), .text(producer), .text(payload.probe.alias),
                    .text(payload.probe.platform), .text(payload.probe.timezone),
                    .text(payload.probe.version), .integer(Int64(receivedAt.timeIntervalSince1970)),
                    .integer(try epoch(payload.status.lastScanAt)), .integer(sequence),
                    .text(sourceJSON)
                ]
            )
            try run(
                """
                INSERT INTO remote_imported_batches(
                       workspace_id, producer_id, sequence, imported_at
                   ) VALUES(?, ?, ?, ?)
                """,
                [
                    .text(workspace), .text(producer), .integer(sequence),
                    .integer(Int64(receivedAt.timeIntervalSince1970))
                ]
            )
            try execute("COMMIT")
            return true
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Account for a batch that was skipped because it belongs to a superseded
    /// Core generation (`RemoteSyncError.supersededEnvelope`).
    ///
    /// Its ciphertext is encrypted to a recipient key no current device holds,
    /// so no device will ever import it — but it still occupies a slot in that
    /// producer's sequence chain. Leaving the watermark behind makes the first
    /// importable batch look like a `sequenceGap` and wedges the stream, so the
    /// skip is recorded exactly like an import for bookkeeping purposes:
    /// `remote_imported_batches` gains the sequence (a re-delivery then dedups)
    /// and the producer's watermark moves forward.
    ///
    /// The watermark only ever moves forward (`MAX`), so a page delivered out of
    /// order can never lower a position an import already reached. The
    /// `remote_machines` row is created when absent, but with none of the probe
    /// metadata invented: the descriptive columns are left at the empty
    /// placeholder the NOT NULL schema requires, and `machineSummaries` skips
    /// such a row so a producer that has only ever sent superseded batches does
    /// not render as a nameless machine. A later current-epoch import fills the
    /// real metadata in through the ordinary upsert.
    func noteSupersededBatch(
        workspaceID: UUID,
        producerID: UUID,
        sequence: Int64,
        receivedAt: Date
    ) throws {
        guard sequence > 0 else { throw RemoteSyncError.invalidPayload }
        let workspace = workspaceID.uuidString.lowercased()
        let producer = producerID.uuidString.lowercased()
        let stamp = Int64(receivedAt.timeIntervalSince1970)
        try execute("BEGIN IMMEDIATE")
        do {
            try run(
                """
                INSERT INTO remote_imported_batches(
                       workspace_id, producer_id, sequence, imported_at
                   ) VALUES(?, ?, ?, ?)
                   ON CONFLICT(workspace_id, producer_id, sequence) DO NOTHING
                """,
                [.text(workspace), .text(producer), .integer(sequence), .integer(stamp)]
            )
            try run(
                """
                INSERT INTO remote_machines(
                       workspace_id, producer_id, alias, platform, timezone, probe_version,
                       last_seen_at, last_scan_at, last_sequence, source_status_json
                   ) VALUES(?, ?, '', '', '', '', 0, 0, ?, '{}')
                   ON CONFLICT(workspace_id, producer_id) DO UPDATE SET
                       last_sequence = MAX(remote_machines.last_sequence, excluded.last_sequence)
                """,
                [.text(workspace), .text(producer), .integer(sequence)]
            )
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// The stored relay cursor for this workspace, but only when it was minted
    /// by `coreDeviceID`. The Relay HMAC-binds every cursor to the device that
    /// consumed it, so a cursor left by an earlier Core (revoked, then this Mac
    /// re-joined as a new Core with the same workspace) would make the Relay
    /// reject the replay with a 400 and wedge the stream. Returning nil on a
    /// mismatch — including a pre-migration row whose `core_device_id` is NULL
    /// — makes the next fetch pass `after: nil`, so the Relay serves from this
    /// device's own server-side cursor and the local stale cursor is discarded.
    public func relayCursor(workspaceID: UUID, coreDeviceID: UUID) throws -> String? {
        let statement = try prepare(
            "SELECT relay_cursor, core_device_id FROM remote_sync_state WHERE workspace_id = ?"
        )
        defer { sqlite3_finalize(statement) }
        bind(.text(workspaceID.uuidString.lowercased()), at: 1, to: statement)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw RemoteSyncError.invalidPayload }
        guard let storedDevice = columnText(statement, 1),
              storedDevice == coreDeviceID.uuidString.lowercased()
        else { return nil }
        return columnText(statement, 0)
    }

    public func recordSync(
        workspaceID: UUID,
        coreDeviceID: UUID,
        cursor: String?,
        errorCode: String?,
        at date: Date = Date()
    ) throws {
        // `core_device_id` moves in lockstep with `relay_cursor`: it is only
        // (re)written when a fresh cursor is supplied, and preserved verbatim
        // whenever the cursor is carried over via COALESCE (the error path
        // passes cursor: nil). That invariant matters — stamping the current
        // device onto a carried-over cursor from another Core would re-arm the
        // exact 400 wedge this fix removes.
        try run(
            """
            INSERT INTO remote_sync_state(
                   workspace_id, relay_cursor, last_sync_at, last_error_code, core_device_id
               ) VALUES(?, ?, ?, ?, ?)
               ON CONFLICT(workspace_id) DO UPDATE SET
                   relay_cursor = COALESCE(excluded.relay_cursor, remote_sync_state.relay_cursor),
                   last_sync_at = excluded.last_sync_at,
                   last_error_code = excluded.last_error_code,
                   core_device_id = CASE
                       WHEN excluded.relay_cursor IS NOT NULL THEN excluded.core_device_id
                       ELSE remote_sync_state.core_device_id
                   END
            """,
            [
                .text(workspaceID.uuidString.lowercased()),
                cursor.map(Binding.text) ?? .null,
                .integer(Int64(date.timeIntervalSince1970)),
                errorCode.map(Binding.text) ?? .null,
                .text(coreDeviceID.uuidString.lowercased())
            ]
        )
    }

    /// If the binding is unreadable, workspace attribution comes from the
    /// ledger itself. This view is for historical display only.
    func historicalMachineSummaries(workspaceID: UUID?, now: Date = Date()) throws -> [RemoteMachineSummary] {
        if let workspaceID { return try machineSummaries(workspaceID: workspaceID, now: now) }

        let statement = try prepare("SELECT DISTINCT workspace_id FROM remote_machines ORDER BY workspace_id")
        defer { sqlite3_finalize(statement) }
        var workspaces: [UUID] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW, let raw = columnText(statement, 0),
                  let workspace = UUID(uuidString: raw)
            else { throw RemoteSyncError.invalidPayload }
            workspaces.append(workspace)
        }
        return try workspaces.flatMap { try machineSummaries(workspaceID: $0, now: now) }
    }

    public func machineSummaries(
        workspaceID: UUID,
        now: Date = Date()
    ) throws -> [RemoteMachineSummary] {
        let workspace = workspaceID.uuidString.lowercased()
        // `alias <> ''` excludes the watermark-only rows `noteSupersededBatch`
        // creates for a producer whose batches were all superseded. A real
        // import always carries a 1...96 character alias (the payload decoder
        // enforces it), so this can never hide a machine that actually reported.
        let statement = try prepare(
            """
            SELECT producer_id, alias, platform, probe_version, last_seen_at,
                      last_scan_at, last_sequence, source_status_json
               FROM remote_machines WHERE workspace_id = ? AND alias <> ''
               ORDER BY alias, producer_id
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(.text(workspace), at: 1, to: statement)
        var summaries: [RemoteMachineSummary] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW, let producerRaw = columnText(statement, 0),
                  let producerID = UUID(uuidString: producerRaw),
                  let alias = columnText(statement, 1),
                  let platform = columnText(statement, 2),
                  let version = columnText(statement, 3),
                  let sourceJSON = columnText(statement, 7),
                  let sourceData = sourceJSON.data(using: .utf8),
                  let sourceStatuses = try? JSONDecoder().decode([String: String].self, from: sourceData)
            else { throw RemoteSyncError.invalidPayload }
            let usage = try aggregateUsage(
                workspace: workspace,
                producer: producerRaw,
                now: now
            )
            let expectedReportInterval = try expectedReportIntervalSeconds(
                workspace: workspace,
                producer: producerRaw
            )
            summaries.append(
                RemoteMachineSummary(
                    workspaceID: workspaceID,
                    producerID: producerID,
                    alias: alias,
                    platform: platform,
                    probeVersion: version,
                    lastSeenAt: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 4))),
                    lastScanAt: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 5))),
                    expectedReportIntervalSeconds: expectedReportInterval,
                    lastSequence: sqlite3_column_int64(statement, 6),
                    sourceStatuses: sourceStatuses,
                    todayTokens: usage.today,
                    last7DaysTokens: usage.week,
                    last30DaysTokens: usage.month,
                    allTimeTokens: usage.all,
                    last30DaysCostUSD: usage.cost,
                    byTool: usage.byTool
                )
            )
        }
        return summaries
    }

    /// Build provider snapshots from only the machines the user selected for
    /// this Core's totals. The caller passes the same stable IDs shown by
    /// `machineSummaries`; unknown, revoked, and cross-workspace IDs simply do
    /// not match a row.
    public func costSnapshots(
        workspaceID: UUID,
        selectedMachineIDs: Set<String>,
        now: Date = Date(),
        replacements: [String: Date] = [:]
    ) throws -> [ToolType: CostSnapshot] {
        let workspace = workspaceID.uuidString.lowercased()
        let prefix = workspace + ":"
        let selectedProducers = Set(selectedMachineIDs.compactMap { raw -> String? in
            let normalized = raw.lowercased()
            guard normalized.hasPrefix(prefix) else { return nil }
            let producer = String(normalized.dropFirst(prefix.count))
            guard UUID(uuidString: producer) != nil else { return nil }
            return producer
        })
        guard !selectedProducers.isEmpty else { return [:] }

        let statement = try prepare(
            """
            SELECT producer_id, tool, occurred_at, model, input_tokens, output_tokens,
                   cache_read_tokens, cache_creation_tokens, reasoning_tokens,
                   tool_tokens, total_only_tokens, request_count, service_tier
              FROM remote_usage_facts WHERE workspace_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(.text(workspace), at: 1, to: statement)
        var builders: [ToolType: RemoteCostSnapshotBuilder] = [:]
        var contributingProducers: [ToolType: Set<String>] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let producer = columnText(statement, 0),
                  selectedProducers.contains(producer),
                  let rawTool = columnText(statement, 1),
                  let tool = ToolType(rawValue: rawTool),
                  tool.supportsTokenCost
            else { continue }
            let occurredAt = Date(
                timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 2))
            )
            let replacement = replacements[prefix + producer] ?? replacements[producer]
            guard occurredAt <= now, replacement.map({ occurredAt < $0 }) ?? true else { continue }
            let row = UsageRow(
                tool: rawTool,
                model: columnText(statement, 3),
                input: Int(sqlite3_column_int64(statement, 4)),
                output: Int(sqlite3_column_int64(statement, 5)),
                cacheRead: Int(sqlite3_column_int64(statement, 6)),
                cacheCreation: Int(sqlite3_column_int64(statement, 7)),
                reasoning: Int(sqlite3_column_int64(statement, 8)),
                toolTokens: Int(sqlite3_column_int64(statement, 9)),
                totalOnly: sqlite3_column_type(statement, 10) == SQLITE_NULL
                    ? nil : Int(sqlite3_column_int64(statement, 10)),
                serviceTier: columnText(statement, 12)
            )
            var builder = builders[tool] ?? RemoteCostSnapshotBuilder(tool: tool, now: now)
            builder.add(
                occurredAt: occurredAt,
                model: row.model,
                tokens: row.tokenTotal,
                costUSD: costUSD(row),
                requestCount: Int(sqlite3_column_int64(statement, 11))
            )
            builders[tool] = builder
            contributingProducers[tool, default: []].insert(producer)
        }
        return Dictionary(uniqueKeysWithValues: builders.map { tool, builder in
            (tool, builder.snapshot(sourceCount: contributingProducers[tool]?.count ?? 0))
        })
    }

    private func expectedReportIntervalSeconds(
        workspace: String,
        producer: String
    ) throws -> TimeInterval? {
        let statement = try prepare(
            """
            SELECT imported_at FROM remote_imported_batches
             WHERE workspace_id = ? AND producer_id = ?
             ORDER BY sequence DESC LIMIT 8
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(.text(workspace), at: 1, to: statement)
        bind(.text(producer), at: 2, to: statement)
        var stamps: [Int64] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            stamps.append(sqlite3_column_int64(statement, 0))
        }
        let ordered = stamps.sorted()
        let gaps = zip(ordered, ordered.dropFirst())
            .map { $1 - $0 }
            .filter { $0 >= 15 && $0 <= 86_400 }
            .sorted()
        guard !gaps.isEmpty else { return nil }
        let middle = gaps.count / 2
        if gaps.count.isMultiple(of: 2) {
            return TimeInterval(gaps[middle - 1] + gaps[middle]) / 2
        }
        return TimeInterval(gaps[middle])
    }

    private func aggregateUsage(
        workspace: String,
        producer: String,
        now: Date
    ) throws -> (today: Int, week: Int, month: Int, all: Int, cost: Double, byTool: [RemoteToolUsageSummary]) {
        let calendar = Calendar.current
        let startToday = calendar.startOfDay(for: now)
        let startWeek = calendar.date(byAdding: .day, value: -6, to: startToday) ?? startToday
        let startMonth = calendar.date(byAdding: .day, value: -29, to: startToday) ?? startToday
        let statement = try prepare(
            """
            SELECT tool, occurred_at, model, input_tokens, output_tokens,
                      cache_read_tokens, cache_creation_tokens, reasoning_tokens,
                      tool_tokens, total_only_tokens, service_tier
               FROM remote_usage_facts WHERE workspace_id = ? AND producer_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(.text(workspace), at: 1, to: statement)
        bind(.text(producer), at: 2, to: statement)
        var today = 0, week = 0, month = 0, all = 0
        var byTool: [String: (tokens: Int, cost: Double)] = [:]
        var monthCost = 0.0
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let tool = columnText(statement, 0) else { continue }
            let date = Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 1)))
            // A signed Probe may still have a clock that is ahead of Core.
            // Keep the fact in the ledger, but do not surface it in any usage
            // aggregate until its occurrence time has actually arrived.
            guard date <= now else { continue }
            let row = UsageRow(
                tool: tool,
                model: columnText(statement, 2),
                input: Int(sqlite3_column_int64(statement, 3)),
                output: Int(sqlite3_column_int64(statement, 4)),
                cacheRead: Int(sqlite3_column_int64(statement, 5)),
                cacheCreation: Int(sqlite3_column_int64(statement, 6)),
                reasoning: Int(sqlite3_column_int64(statement, 7)),
                toolTokens: Int(sqlite3_column_int64(statement, 8)),
                totalOnly: sqlite3_column_type(statement, 9) == SQLITE_NULL
                    ? nil : Int(sqlite3_column_int64(statement, 9)),
                serviceTier: columnText(statement, 10)
            )
            let tokens = row.tokenTotal
            all = clampedAdd(all, tokens)
            if date >= startToday { today = clampedAdd(today, tokens) }
            if date >= startWeek { week = clampedAdd(week, tokens) }
            if date >= startMonth {
                month = clampedAdd(month, tokens)
                let cost = costUSD(row)
                monthCost += cost
                byTool[tool, default: (0, 0)].tokens += tokens
                byTool[tool, default: (0, 0)].cost += cost
            }
        }
        return (
            today, week, month, all, monthCost,
            byTool.map { RemoteToolUsageSummary(tool: $0.key, tokens: $0.value.tokens, costUSD: $0.value.cost) }
                .sorted { $0.tokens > $1.tokens }
        )
    }

    private func clampedAdd(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : sum
    }

    struct ForwardingHour: Hashable, Sendable {
        let tool: String
        let hour: Int64
    }

    struct ForwardingFact: Sendable {
        let tool: String
        let time: Int64
        let tokens: Int64
        let wire: SyncJSON
    }

    struct ForwardingSnapshot: Sendable {
        let revision: Int64
        let firstSequence: Int64?
        let sequence: Int64
        let stuck: Bool
        let facts: [ForwardingFact]
        let dirty: Set<ForwardingHour>
        let more: Bool
        let nextDue: Int64?
        let readHours: Set<Int64>
        let isCorrection: Bool
        let end: Int64?
    }

    func forwardingRevision() throws -> Int64 {
        try scalarInt64("SELECT revision FROM remote_forwarding_revision WHERE id=1", []) ?? 0
    }

    func forwardingRevision(workspace: UUID, producer: UUID) throws -> Int64 {
        try scalarInt64("""
            SELECT revision FROM remote_forwarding_producer_revision WHERE workspace=? AND producer=?
            """, [.text(workspace.uuidString.lowercased()), .text(producer.uuidString.lowercased())]) ?? 0
    }

    /// All reads share one SQLite snapshot, including when another connection
    /// imports a correction while the publisher is looking at these facts.
    func forwardingSnapshot(workspace: UUID, producer: UUID, through revision: Int64,
                            now: Int64? = nil, frontier: Int64? = nil, backfill: Bool = true,
                            dueFrom: Int64? = nil, limit: Int = 4_000) throws -> ForwardingSnapshot {
        let workspaceID = workspace.uuidString.lowercased()
        let producerID = producer.uuidString.lowercased()
        let identity: [Binding] = [.text(workspaceID), .text(producerID)]
        try execute("BEGIN")
        do {
            let currentRevision = try forwardingRevision(workspace: workspace, producer: producer)
            let first = try scalarInt64("""
                SELECT MIN(sequence) FROM remote_imported_batches WHERE workspace_id=? AND producer_id=?
                """, identity)
            let sequence = try scalarInt64("""
                SELECT last_sequence FROM remote_machines WHERE workspace_id=? AND producer_id=?
                """, identity) ?? 0
            let sources = try scalarText("""
                SELECT source_status_json FROM remote_machines WHERE workspace_id=? AND producer_id=?
                """, identity)
            let states = sources.flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) }
            let dirtyRows = try prepare("""
                SELECT tool,hour,revision FROM remote_forwarding_dirty WHERE workspace=? AND producer=? AND revision>?
                """)
            defer { sqlite3_finalize(dirtyRows) }
            for (index, value) in (identity + [.integer(revision)]).enumerated() {
                bind(value, at: Int32(index + 1), to: dirtyRows)
            }
            var dirty: Set<ForwardingHour> = []
            var revisionsByHour: [Int64: Set<Int64>] = [:]
            while true {
                let result = sqlite3_step(dirtyRows)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW, let tool = columnText(dirtyRows, 0) else {
                    throw RemoteSyncError.invalidPayload
                }
                let hour = sqlite3_column_int64(dirtyRows, 1)
                dirty.insert(.init(tool: tool, hour: hour))
                revisionsByHour[hour, default: []].insert(sqlite3_column_int64(dirtyRows, 2))
            }

            var more = false
            var nextDue: Int64?
            var readHours: Set<Int64> = []
            var correction = false
            var end: Int64?
            var ranges = [Int64.min..<Int64.max]
            if let now {
                nextDue = try scalarInt64("""
                    SELECT MIN(occurred_at) FROM remote_usage_facts
                    WHERE workspace_id=? AND producer_id=? AND occurred_at>?
                    """, identity + [.integer(now)])
                let dirtyHours = Set(dirty.map(\.hour))
                let dueHour = dueFrom.flatMap { due in
                    due <= now ? due - ((due % 3600 + 3600) % 3600) : nil
                }
                let revisitsPrefix = dueHour.map { $0 < (frontier ?? .min) } == true
                correction = revisitsPrefix || (!dirtyHours.isEmpty &&
                    (!backfill || dirtyHours.contains { $0 < (frontier ?? .min) }))
                if correction {
                    // Keep hours touched by the same write together. Distinct
                    // groups and the due range share the chronological page budget.
                    var byRevision: [Int64: Set<Int64>] = [:]
                    for (hour, revisions) in revisionsByHour {
                        for revision in revisions { byRevision[revision, default: []].insert(hour) }
                    }
                    // A later write can replace an hour's latest dirty revision.
                    // Move edges outlive that revision until both ends are clean.
                    let moves = try prepare("""
                        SELECT first_hour,second_hour FROM remote_forwarding_moves WHERE workspace=? AND producer=?
                        """)
                    defer { sqlite3_finalize(moves) }
                    for (index, value) in identity.enumerated() {
                        bind(value, at: Int32(index + 1), to: moves)
                    }
                    var links: [Int64: Set<Int64>] = [:]
                    while true {
                        let status = sqlite3_step(moves)
                        if status == SQLITE_DONE { break }
                        guard status == SQLITE_ROW else { throw RemoteSyncError.invalidPayload }
                        let first = sqlite3_column_int64(moves, 0)
                        let second = sqlite3_column_int64(moves, 1)
                        links[first, default: []].insert(second)
                        links[second, default: []].insert(first)
                    }
                    var selected: Set<Int64> = []
                    var used = 0
                    for revision in byRevision.keys.sorted() {
                        guard let seed = byRevision[revision], !seed.isSubset(of: selected) else { continue }
                        var linked = seed
                        var queue = Array(seed)
                        while let hour = queue.popLast() {
                            for neighbor in links[hour] ?? [] where linked.insert(neighbor).inserted {
                                queue.append(neighbor)
                            }
                            for sibling in revisionsByHour[hour] ?? [] {
                                for other in byRevision[sibling] ?? [] where linked.insert(other).inserted {
                                    queue.append(other)
                                }
                            }
                        }
                        let group = linked.subtracting(selected)
                        var rows = 0
                        for hour in group where hour <= now {
                            rows += Int(try scalarInt64("""
                                SELECT COUNT(*) FROM remote_usage_facts WHERE workspace_id=? AND producer_id=?
                                AND occurred_at>=? AND occurred_at<?
                                """, identity + [.integer(hour), .integer(min(hour + 3600, now + 1))]) ?? 0)
                        }
                        if !selected.isEmpty, used + rows > limit || selected.count + group.count > 24 { break }
                        selected.formUnion(group)
                        used += rows
                    }
                    more = !dirtyHours.isSubset(of: selected)
                    readHours = selected
                    ranges = selected.filter { $0 <= now }.sorted().map { $0..<min($0 + 3600, now + 1) }
                    if let dueHour {
                        if more || used >= limit {
                            end = dueHour
                            more = true
                        } else {
                            let page = try dueHourPage(identity: identity, start: dueHour, now: now,
                                                       limit: max(1, limit - used))
                            ranges.append(dueHour..<page.upper)
                            end = page.end
                            more = page.more
                        }
                    }
                    var merged: [Range<Int64>] = []
                    for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                        if let last = merged.last, last.upperBound >= range.lowerBound {
                            merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
                        } else {
                            merged.append(range)
                        }
                    }
                    ranges = merged
                } else {
                    let start = backfill ? (frontier ?? .min) : (dueHour ?? .max)
                    let page = try dueHourPage(identity: identity, start: start, now: now, limit: limit)
                    end = page.end
                    more = page.more
                    ranges = start < page.upper ? [start..<page.upper] : []
                }
            }
            let rows = try prepare("""
                SELECT event_key,tool,occurred_at,model,input_tokens,output_tokens,cache_read_tokens,
                       cache_creation_tokens,reasoning_tokens,tool_tokens,total_only_tokens,
                       request_count,service_tier,accounting,parser_version,source_generation
                FROM remote_usage_facts WHERE workspace_id=? AND producer_id=? AND occurred_at>=? AND occurred_at<?
                ORDER BY occurred_at
                """)
            defer { sqlite3_finalize(rows) }
            var facts: [ForwardingFact] = []
            for range in ranges {
                let bindings = identity + [.integer(range.lowerBound), .integer(range.upperBound)]
                for (index, value) in bindings.enumerated() { bind(value, at: Int32(index + 1), to: rows) }
                while true {
                    let result = sqlite3_step(rows)
                    if result == SQLITE_DONE { break }
                    guard result == SQLITE_ROW, let key = columnText(rows, 0), let tool = columnText(rows, 1) else {
                        throw RemoteSyncError.invalidPayload
                    }
                    try Task.checkCancellation()
                    func number(_ index: Int32) -> Int64 { sqlite3_column_int64(rows, index) }
                    func text(_ index: Int32) -> SyncJSON {
                        columnText(rows, index).map(SyncJSON.string) ?? .null
                    }
                    let total: SyncJSON = sqlite3_column_type(rows, 10) == SQLITE_NULL ? .null : .int(number(10))
                    let output = tool == "antigravity" && number(5) > 0
                        ? number(5) : number(5) + number(8) + number(9)
                    let time = number(2)
                    readHours.insert(time - ((time % 3600 + 3600) % 3600))
                    let wire: SyncJSON = .object([
                        "lid": .string(UsageSummaryInput.legacyID(workspace: workspaceID, producer: producerID, eventKey: key)),
                        "t": .int(time), "m": text(3), "in": .int(number(4)), "out": .int(number(5)),
                        "cr": .int(number(6)), "cw": .int(number(7)), "rs": .int(number(8)), "tl": .int(number(9)),
                        "total": total, "n": .int(number(11)), "tier": text(12), "acct": text(13),
                        "p": .int(number(14)), "g": .int(number(15)),
                        "ex": tool == "grok" && total != .null ? .string("context_size") : .null
                    ])
                    facts.append(.init(tool: tool, time: time,
                                       tokens: total.number ?? (number(4) + number(6) + number(7) + output), wire: wire))
                }
                sqlite3_reset(rows)
            }
            try execute("COMMIT")
            return .init(revision: currentRevision, firstSequence: first, sequence: sequence,
                         stuck: states?.values.contains("stuck") == true, facts: facts, dirty: dirty,
                         more: more, nextDue: nextDue, readHours: readHours, isCorrection: correction, end: end)
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func dueHourPage(identity: [Binding], start: Int64, now: Int64, limit: Int) throws
        -> (upper: Int64, end: Int64?, more: Bool) {
        guard let boundary = try scalarInt64("""
            SELECT occurred_at FROM remote_usage_facts
            WHERE workspace_id=? AND producer_id=? AND occurred_at>=? AND occurred_at<=?
            ORDER BY occurred_at LIMIT 1 OFFSET ?
            """, identity + [.integer(start), .integer(now), .integer(Int64(limit))]) else {
            return (now + 1, nil, false)
        }
        let hour = boundary - ((boundary % 3600 + 3600) % 3600)
        let earliest = try scalarInt64("""
            SELECT MIN(occurred_at) FROM remote_usage_facts
            WHERE workspace_id=? AND producer_id=? AND occurred_at>=? AND occurred_at<=?
            """, identity + [.integer(start), .integer(now)]) ?? boundary
        let end = earliest >= hour ? hour + 3600 : hour
        let more = try scalarInt64("""
            SELECT 1 FROM remote_usage_facts WHERE workspace_id=? AND producer_id=?
            AND occurred_at>=? AND occurred_at<=? LIMIT 1
            """, identity + [.integer(end), .integer(now)]) != nil
        return (min(now + 1, end), end, more)
    }

    func confirmForwardingSnapshot(workspace: UUID, producer: UUID, revision: Int64,
                                   hours: [Int64]? = nil) throws {
        let identity: [Binding] = [.text(workspace.uuidString.lowercased()), .text(producer.uuidString.lowercased()), .integer(revision)]
        let delete = "DELETE FROM remote_forwarding_dirty WHERE workspace=? AND producer=? AND revision<=?"
        try execute("BEGIN IMMEDIATE")
        do {
            if let hours {
                for hour in hours { try run(delete + " AND hour=?", identity + [.integer(hour)]) }
            } else {
                try run(delete, identity)
            }
            try run("""
                DELETE FROM remote_forwarding_moves AS m WHERE workspace=? AND producer=?
                AND NOT EXISTS (
                    SELECT 1 FROM remote_forwarding_dirty AS d
                    WHERE d.workspace=m.workspace AND d.producer=m.producer
                    AND d.hour IN (m.first_hour,m.second_hour)
                )
                """, Array(identity.prefix(2)))
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private struct UsageRow {
        let tool: String
        let model: String?
        let input: Int
        let output: Int
        let cacheRead: Int
        let cacheCreation: Int
        let reasoning: Int
        let toolTokens: Int
        let totalOnly: Int?
        let serviceTier: String?
        var tokenTotal: Int {
            if tool == "antigravity" {
                return totalOnly ?? input + antigravityOutput + cacheRead + cacheCreation
            }
            return totalOnly ?? input + output + cacheRead + cacheCreation + reasoning + toolTokens
        }

        /// An AntiGravity turn's whole output. vibebar-probe reports the
        /// `.db` usage fields as they are — `output` is field 3, `reasoning`
        /// field 9, `tool` field 10 — and field 3 already includes the other
        /// two (`CostUsageScanner.antigravityOutputTokens`); they are only a
        /// fallback when field 3 is missing. Adding them counted the output
        /// twice.
        var antigravityOutput: Int {
            output > 0 ? output : reasoning + toolTokens
        }
    }

    private func costUSD(_ row: UsageRow) -> Double {
        guard row.totalOnly == nil, let model = row.model else { return 0 }
        switch row.tool {
        case "codex":
            return CostUsagePricing.codexCostUSD(
                model: model,
                inputTokens: row.input + row.cacheRead,
                cachedInputTokens: row.cacheRead,
                outputTokens: row.output,
                serviceTier: row.serviceTier
            ) ?? 0
        case "claude":
            return CostUsagePricing.claudeCostUSD(
                model: model,
                inputTokens: row.input,
                cacheReadInputTokens: row.cacheRead,
                cacheCreationInputTokens: row.cacheCreation,
                outputTokens: row.output,
                isFast: row.serviceTier == "fast" || row.serviceTier == "priority"
            ) ?? 0
        case "antigravity":
            return CostUsagePricing.antigravityCostUSD(
                model: model,
                inputTokens: row.input,
                cacheReadInputTokens: row.cacheRead,
                cacheCreationInputTokens: row.cacheCreation,
                outputTokens: row.antigravityOutput
            ) ?? 0
        case "grok":
            return CostUsagePricing.grokCostUSD(
                model: model,
                inputTokens: row.input + row.cacheRead,
                cachedInputTokens: row.cacheRead,
                outputTokens: row.output
            ) ?? 0
        default:
            return 0
        }
    }

    private func upsertUsage(
        workspace: String,
        producer: String,
        usage: RemoteIngestPayload.Usage
    ) throws {
        try run(
            """
            INSERT INTO remote_usage_facts(
                   workspace_id, producer_id, event_key, source_key, source_generation,
                   tool, occurred_at, observed_at, model, input_tokens, output_tokens,
                   cache_read_tokens, cache_creation_tokens, reasoning_tokens, tool_tokens,
                   total_only_tokens, request_count, service_tier, accounting, parser_version
               ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
               ON CONFLICT(workspace_id, producer_id, event_key) DO UPDATE SET
                   source_key = excluded.source_key,
                   source_generation = excluded.source_generation,
                   tool = excluded.tool,
                   occurred_at = excluded.occurred_at,
                   observed_at = excluded.observed_at,
                   model = excluded.model,
                   input_tokens = excluded.input_tokens,
                   output_tokens = excluded.output_tokens,
                   cache_read_tokens = excluded.cache_read_tokens,
                   cache_creation_tokens = excluded.cache_creation_tokens,
                   reasoning_tokens = excluded.reasoning_tokens,
                   tool_tokens = excluded.tool_tokens,
                   total_only_tokens = excluded.total_only_tokens,
                   request_count = excluded.request_count,
                   service_tier = excluded.service_tier,
                   accounting = excluded.accounting,
                   parser_version = excluded.parser_version
            """,
            [
                .text(workspace), .text(producer), .text(usage.eventKey), .text(usage.sourceKey),
                .integer(Int64(usage.sourceGeneration)), .text(usage.tool),
                .integer(try epoch(usage.occurredAt)), .integer(try epoch(usage.observedAt)),
                usage.model.map(Binding.text) ?? .null, .integer(Int64(usage.tokens.input)),
                .integer(Int64(usage.tokens.output)), .integer(Int64(usage.tokens.cacheRead)),
                .integer(Int64(usage.tokens.cacheCreation)), .integer(Int64(usage.tokens.reasoning)),
                .integer(Int64(usage.tokens.tool)),
                usage.tokens.totalOnly.map { .integer(Int64($0)) } ?? .null,
                .integer(Int64(usage.requestCount)), usage.serviceTier.map(Binding.text) ?? .null,
                .text(usage.accounting), .integer(Int64(usage.parserVersion))
            ]
        )
    }

    private func sourceGeneration(
        workspace: String,
        producer: String,
        sourceKey: String
    ) throws -> Int? {
        try scalarInt64(
            """
            SELECT generation FROM remote_source_generations
            WHERE workspace_id = ? AND producer_id = ? AND source_key = ?
            """,
            [.text(workspace), .text(producer), .text(sourceKey)]
        ).map(Int.init)
    }

    private func upsertSourceGeneration(
        workspace: String,
        producer: String,
        sourceKey: String,
        generation: Int,
        tool: String,
        observedAt: Int64
    ) throws {
        try run(
            """
            INSERT INTO remote_source_generations(
                   workspace_id, producer_id, source_key, generation, tool, observed_at
               ) VALUES(?, ?, ?, ?, ?, ?)
               ON CONFLICT(workspace_id, producer_id, source_key) DO UPDATE SET
                   generation = excluded.generation,
                   tool = excluded.tool,
                   observed_at = excluded.observed_at
            """,
            [
                .text(workspace), .text(producer), .text(sourceKey),
                .integer(Int64(generation)), .text(tool), .integer(observedAt)
            ]
        )
    }

    private enum Binding {
        case text(String)
        case integer(Int64)
        case null
    }

    private func epoch(_ value: String) throws -> Int64 {
        guard let date = RemoteProtocolCrypto.parseTimestamp(value) else {
            throw RemoteSyncError.invalidPayload
        }
        return Int64(date.timeIntervalSince1970)
    }

    private func execute(_ sql: String) throws {
        guard let database, sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw RemoteSyncError.invalidPayload
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement
        else { throw RemoteSyncError.invalidPayload }
        return statement
    }

    private func run(_ sql: String, _ bindings: [Binding]) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        for (index, value) in bindings.enumerated() {
            bind(value, at: Int32(index + 1), to: statement)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw RemoteSyncError.invalidPayload
        }
    }

    private func scalarInt64(_ sql: String, _ bindings: [Binding]) throws -> Int64? {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        for (index, value) in bindings.enumerated() {
            bind(value, at: Int32(index + 1), to: statement)
        }
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw RemoteSyncError.invalidPayload }
        return sqlite3_column_type(statement, 0) == SQLITE_NULL
            ? nil : sqlite3_column_int64(statement, 0)
    }

    private func scalarText(_ sql: String, _ bindings: [Binding]) throws -> String? {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        for (index, value) in bindings.enumerated() {
            bind(value, at: Int32(index + 1), to: statement)
        }
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw RemoteSyncError.invalidPayload }
        return columnText(statement, 0)
    }

    private func bind(_ value: Binding, at index: Int32, to statement: OpaquePointer) {
        switch value {
        case let .text(text): sqlite3_bind_text(statement, index, text, -1, transient)
        case let .integer(integer): sqlite3_bind_int64(statement, index, integer)
        case .null: sqlite3_bind_null(statement, index)
        }
    }

    private func columnText(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard let raw = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: raw)
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}
