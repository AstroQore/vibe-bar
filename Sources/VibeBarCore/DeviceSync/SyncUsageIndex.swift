import Foundation

struct SyncLocalUsageID: Sendable, Equatable {
    let id: String
    let tool: ToolType
    let timestamp: Int64
}

struct SyncUsageAttachment: Sendable, Equatable {
    let url: URL
    let localDevice: String
    let devices: Set<String>
    var adopted: AdoptedUsage? = nil
    var published = false
    var authoritative = false
    var useLegacyTotals = true
    var excludedLegacyDevices: Set<String> = []
    var excludedDevices: Set<String> = []
    var revokedDevices: Set<String> = []
}

extension SyncStore {
    static func writerBoundsSchema(attached: Bool = false) -> String {
        """
        CREATE TABLE IF NOT EXISTS \(attached ? "device_usage." : "")usage_writer_bounds (
            device TEXT PRIMARY KEY, lower_ts INTEGER NOT NULL
        ) WITHOUT ROWID;
        """
    }

    static let usageIndexSchema = """
        CREATE TABLE IF NOT EXISTS usage_index_heads (owner TEXT PRIMARY KEY, head INTEGER NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS usage_local_ids (
            id TEXT PRIMARY KEY, tool TEXT NOT NULL, ts INTEGER NOT NULL
        ) WITHOUT ROWID;
        \(writerBoundsSchema())
        CREATE TABLE IF NOT EXISTS usage_replacements (
            via TEXT PRIMARY KEY, ts INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS usage_remote_events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            device TEXT NOT NULL, record_key BLOB NOT NULL, wire_id TEXT NOT NULL, rank INTEGER NOT NULL,
            parser INTEGER NOT NULL, position INTEGER NOT NULL, native_id TEXT, via TEXT,
            tool TEXT NOT NULL, harness TEXT NOT NULL, ts INTEGER NOT NULL, day TEXT NOT NULL, model TEXT NOT NULL,
            session_id TEXT, status TEXT, project TEXT, service_tier TEXT,
            fresh_input INTEGER NOT NULL, output INTEGER NOT NULL, cache_read INTEGER NOT NULL,
            cache_creation INTEGER NOT NULL, cache_1h INTEGER NOT NULL, reported_cost INTEGER, cost_micros INTEGER,
            winner INTEGER NOT NULL, source_day TEXT, basis_cost INTEGER
        );
        CREATE INDEX IF NOT EXISTS usage_remote_record ON usage_remote_events(device,record_key);
        CREATE INDEX IF NOT EXISTS usage_remote_rank ON usage_remote_events(
            native_id,rank,parser DESC,device,wire_id DESC,position DESC
        ) WHERE native_id IS NOT NULL;
        CREATE INDEX IF NOT EXISTS usage_remote_ts ON usage_remote_events(ts);
        CREATE INDEX IF NOT EXISTS usage_remote_visible_ts ON usage_remote_events(ts DESC,id) WHERE winner=1;
        CREATE INDEX IF NOT EXISTS usage_remote_visible_device ON usage_remote_events(device,ts) WHERE winner=1;
        CREATE INDEX IF NOT EXISTS usage_remote_visible_harness ON usage_remote_events(harness,ts) WHERE winner=1;
        CREATE INDEX IF NOT EXISTS usage_remote_via ON usage_remote_events(via,ts) WHERE via IS NOT NULL;
        CREATE TABLE IF NOT EXISTS usage_remote_slots (
            ts INTEGER NOT NULL, device TEXT NOT NULL, tool TEXT NOT NULL, harness TEXT NOT NULL,
            day TEXT NOT NULL, model TEXT NOT NULL, project TEXT, status TEXT,
            fresh_input INTEGER NOT NULL, output INTEGER NOT NULL, cache_read INTEGER NOT NULL,
            cache_creation INTEGER NOT NULL, cost_micros INTEGER, requests INTEGER NOT NULL, unpriced INTEGER NOT NULL,
            max_prompt INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS usage_remote_slots_ts ON usage_remote_slots(ts);
        CREATE TABLE IF NOT EXISTS usage_coverage (device TEXT PRIMARY KEY, record_key BLOB NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS usage_cost_coverage (device TEXT PRIMARY KEY, record_key BLOB NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS usage_cost_days (
            device TEXT NOT NULL, record_key BLOB NOT NULL, tool TEXT NOT NULL, day TEXT NOT NULL,
            early INTEGER NOT NULL, tokens INTEGER NOT NULL, micros INTEGER NOT NULL, models BLOB, account TEXT NOT NULL,
            PRIMARY KEY(device,record_key)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS usage_cost_day ON usage_cost_days(device,tool,day);
        CREATE TABLE IF NOT EXISTS usage_legacy (
            device TEXT NOT NULL, record_key BLOB NOT NULL, day TEXT NOT NULL, tool TEXT NOT NULL,
            harness TEXT NOT NULL, model TEXT NOT NULL, requests INTEGER NOT NULL, fresh_input INTEGER NOT NULL,
            output INTEGER NOT NULL, cache_read INTEGER NOT NULL, cache_creation INTEGER NOT NULL,
            cost_micros INTEGER NOT NULL, unpriced INTEGER NOT NULL, failed INTEGER NOT NULL,
            tool_total INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY(device,record_key,model)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS usage_legacy_day ON usage_legacy(day);
        CREATE TEMP TABLE IF NOT EXISTS usage_slot_dirty (ts INTEGER PRIMARY KEY) WITHOUT ROWID;
        CREATE TEMP TABLE IF NOT EXISTS usage_dirty (id TEXT PRIMARY KEY) WITHOUT ROWID;
        CREATE TEMP TABLE IF NOT EXISTS usage_local_stage (id TEXT PRIMARY KEY, tool TEXT NOT NULL, ts INTEGER NOT NULL) WITHOUT ROWID;
        """

    /// Raise when the index learns a record kind or a field it used to skip.
    static let usageIndexFormat: Int64 = 4

    static func prepareUsageIndex(_ db: SyncDatabase) throws {
        let existing = Set(try db.all("SELECT name FROM sqlite_master WHERE type='table'").compactMap { $0[0].text })
        let nativeTables: Set<String> = ["usage_remote_events", "usage_remote_slots", "usage_legacy",
            "usage_coverage", "usage_cost_coverage", "usage_cost_days", "usage_token_days", "usage_token_coverage",
            "usage_cursor_utc", "usage_replacements", "usage_local_ids"]
        let legacyTables: Set<String> = ["usage_legacy_facts", "usage_legacy_rejected_parts", "usage_legacy_coverage",
            "usage_summary_subjects", "usage_summary_handoffs"]
        func renewGeneration(_ key: String) throws {
            guard existing.contains("metadata") else { return }
            try db.run("INSERT OR REPLACE INTO metadata VALUES (?,?)",
                       [.text(key), .bytes(SyncJSON.string(UUID().uuidString).encoded())])
        }
        try db.transaction {
            try db.exec(usageIndexSchema)
            try db.exec(legacyUsageIndexSchema)
            try db.exec(SyncTokenAuthority.schema)
            if !nativeTables.isSubset(of: existing) || !existing.contains("usage_index_heads") {
                try db.exec("DELETE FROM usage_index_heads; DELETE FROM usage_remote_slots;")
                try renewGeneration("usage_authority_index_generation")
                if existing.contains("metadata") {
                    try db.run("DELETE FROM metadata WHERE key='usage_slots_v1'")
                }
            }
            if !legacyTables.isSubset(of: existing) {
                try db.exec("DELETE FROM usage_legacy_index_heads")
                try renewGeneration("usage_authority_legacy_generation")
            }
        }
        // A build that reads more record kinds than the one before it must
        // read every other device's usage again: the per-owner head says how
        // far the old build got, not what it understood. Local rows stay.
        try db.exec("CREATE TABLE IF NOT EXISTS usage_index_format (version INTEGER PRIMARY KEY) WITHOUT ROWID")
        if try db.all("SELECT 1 FROM usage_index_format WHERE version=?", [.int(usageIndexFormat)]).isEmpty {
            try db.transaction {
                try db.exec("DELETE FROM usage_index_heads; DELETE FROM usage_index_format; DROP VIEW IF EXISTS usage_cost_adjusted;")
                try db.run("INSERT INTO usage_index_format VALUES (?)", [.int(usageIndexFormat)])
                try renewGeneration("usage_authority_index_generation")
            }
        }
        if try !db.all("PRAGMA table_info(usage_remote_events)").contains(where: { $0[1].text == "source_day" }) {
            try db.transaction {
                try db.exec("""
                    ALTER TABLE usage_remote_events ADD COLUMN source_day TEXT;
                    ALTER TABLE usage_remote_events ADD COLUMN basis_cost INTEGER;
                    DELETE FROM usage_remote_events;
                    DELETE FROM usage_index_heads;
                    DELETE FROM usage_remote_slots;
                    """)
                try renewGeneration("usage_authority_index_generation")
            }
        }
        if try !db.all("PRAGMA table_info(usage_legacy)").contains(where: { $0[1].text == "tool_total" }) {
            try db.run("ALTER TABLE usage_legacy ADD COLUMN tool_total INTEGER NOT NULL DEFAULT 0")
        }
        try db.exec(SyncCostAuthority.projectionSchema)
        try db.exec(SyncTokenAuthority.schema)
        try db.exec("""
            CREATE INDEX IF NOT EXISTS usage_remote_tool_day ON usage_remote_events(device,source_day,tool);
            CREATE INDEX IF NOT EXISTS usage_remote_source_day ON usage_remote_events(device,harness,source_day,model);
            CREATE VIEW IF NOT EXISTS usage_legacy_residual_v2 AS
            WITH residual AS (
                SELECT l.device,l.day,l.tool,l.harness,l.model,l.requests=0 AND l.failed=0 AS snapshot_only,
                       MAX(0,l.requests-COUNT(CASE WHEN COALESCE(e.status,'')!='failed' THEN e.id END)) AS requests,
                       MAX(0,l.fresh_input-COALESCE(SUM(e.fresh_input + CASE WHEN l.tool_total=1
                           THEN e.output+e.cache_read+e.cache_creation ELSE 0 END),0)) AS fresh_input,
                       MAX(0,l.output-COALESCE(SUM(e.output),0)) AS output,
                       MAX(0,l.cache_read-COALESCE(SUM(e.cache_read),0)) AS cache_read,
                       MAX(0,l.cache_creation-COALESCE(SUM(e.cache_creation),0)) AS cache_creation,
                       MAX(0,l.cost_micros-COALESCE(SUM(e.basis_cost),0)) AS cost_micros,
                       MAX(0,l.unpriced-COUNT(CASE WHEN e.basis_cost IS NULL AND COALESCE(e.status,'')!='failed' THEN e.id END)) AS unpriced,
                       MAX(0,l.failed-COUNT(CASE WHEN e.status='failed' THEN e.id END)) AS failed
                FROM usage_legacy l LEFT JOIN usage_remote_events e
                 ON e.device=l.device AND e.source_day=l.day AND e.via IS NULL
                AND ((l.tool_total=1 AND e.tool=l.tool) OR
                     (l.tool_total=0 AND e.harness=l.harness
                      AND (e.model=l.model OR (l.requests=0 AND l.failed=0))))
                GROUP BY l.device,l.record_key,l.model
            )
            SELECT device,day,tool,harness,model,requests,fresh_input,output,cache_read,cache_creation,
                   cost_micros,
                   MIN(requests,unpriced) AS unpriced,failed
            FROM residual WHERE requests>0 OR failed>0 OR (snapshot_only AND (cost_micros>0 OR fresh_input+output+cache_read+cache_creation>0));
            """)
    }

    func hasVisibleUsageCoverage(owner: String, key: Data) throws -> Bool {
        let row = try db().all("""
            SELECT payload FROM records WHERE phase=? AND collection='usage' AND owner=? AND bucket=? AND key=?
            """, [.int(Phase.visible.rawValue), .text(owner), .int(Int64(key.first ?? 0)), .bytes(key)])
        guard let payload = row.first?.first?.bytes else { return false }
        return try SyncJSON.parse(payload)["kind"] == .string("usage_coverage")
    }

    func hasCostAuthority(local: String) throws -> Bool {
        try !db().all("SELECT 1 FROM usage_cost_coverage WHERE device=?", [.text(local)]).isEmpty
    }

    func usesPublishedUsage(local: String) throws -> Bool {
        try !db().all("SELECT 1 FROM usage_coverage WHERE device=?", [.text(local)]).isEmpty
    }

    private static let slotSize = UsageLedgerDashboardFacts.slotSeconds
    private static let promptSize = UsageLedgerDashboardFacts.promptBucketTokens

    static func rebuildUsageSlots(_ db: SyncDatabase, all: Bool = false) throws {
        if all {
            try db.run("DELETE FROM usage_remote_slots")
            try db.run("INSERT OR IGNORE INTO usage_slot_dirty SELECT DISTINCT ts/\(slotSize)*\(slotSize) FROM usage_remote_events")
        } else {
            try db.run("DELETE FROM usage_remote_slots WHERE ts IN (SELECT ts FROM usage_slot_dirty)")
        }
        try db.run("""
            INSERT INTO usage_remote_slots
            SELECT d.ts,e.device,e.tool,e.harness,e.day,e.model,e.project,e.status,
                   SUM(e.fresh_input),SUM(e.output),SUM(e.cache_read),SUM(e.cache_creation),
                   SUM(e.cost_micros),COUNT(*),COUNT(*)-COUNT(e.cost_micros),
                   MAX(e.fresh_input+e.cache_read+e.cache_creation)
            FROM usage_slot_dirty AS d CROSS JOIN usage_remote_events AS e
            WHERE e.winner=1 AND e.ts>=d.ts AND e.ts<d.ts+\(slotSize) AND COALESCE(e.status,'')!='failed'
            GROUP BY d.ts,e.device,e.tool,e.harness,e.day,e.model,e.project,e.status,
                     (e.fresh_input+e.cache_read+e.cache_creation)/\(promptSize),
                     (e.fresh_input+e.cache_read+e.cache_creation)>0
            """)
    }

    private static func markSlots(_ db: SyncDatabase, where predicate: String, _ bindings: [SyncDatabase.Value] = []) throws {
        try db.run("""
            INSERT OR IGNORE INTO usage_slot_dirty SELECT DISTINCT ts/\(slotSize)*\(slotSize)
            FROM usage_remote_events WHERE \(predicate)
            """, bindings)
    }

    private static let eligible = usageWinnerEligibility(replacementsTable: "usage_replacements")

    static let usageWinnerOrder = "e.rank,e.parser DESC,e.device,e.wire_id DESC,e.position DESC,e.record_key"

    static func usageWinnerEligibility(replacementsTable: String) -> String {
        let writers = replacementsTable.replacingOccurrences(of: "usage_replacements", with: "usage_writer_bounds")
        return """
            NOT EXISTS (SELECT 1 FROM \(replacementsTable) AS r WHERE r.via=e.via AND e.ts>=r.ts)
            AND NOT EXISTS (SELECT 1 FROM \(writers) AS w WHERE w.device=e.device AND e.ts<w.lower_ts)
            """
    }

    func updateUsageIndex(local: String, devices: [String: SyncDeviceKind],
                          identityBatch: [SyncLocalUsageID]?, floors: [ToolType: Date],
                          now: Date, recordAuthorityRetention: Bool = false, bounds: UsageAuthorityBounds? = nil) throws -> Bool {
        let db = try db()
        let second = Int64(now.timeIntervalSince1970)
        let retention = second - second % 3600 - 400 * 86_400
        var changed = false
        try db.transaction {
            try db.run("DELETE FROM usage_dirty")
            try db.run("DELETE FROM usage_slot_dirty")
            for (owner, kind) in devices {
                try Task.checkCancellation()
                if try Self.updateRemote(owner: owner, kind: kind, db: db) { changed = true }
            }

            var lower: [String: Int64] = [:]
            if let bounds {
                for (id, kind) in devices where kind == .source {
                    guard let plan = bounds.writers[id], !plan.held else { lower[id] = .max; continue }
                    lower[id] = plan.lower
                }
            }
            let rows = try db.all("SELECT device,lower_ts FROM usage_writer_bounds")
            let old = Dictionary(uniqueKeysWithValues: rows.compactMap { row -> (String, Int64)? in
                guard let id = row[0].text, let ts = row[1].int else { return nil }
                return (id, ts)
            })
            for id in Set(lower.keys).union(old.keys) where lower[id] != old[id] {
                changed = true
                try Self.markSlots(db, where: "device=?", [.text(id)])
                try db.run("INSERT OR IGNORE INTO usage_dirty SELECT native_id FROM usage_remote_events WHERE device=? AND native_id IS NOT NULL", [.text(id)])
                try db.run("DELETE FROM usage_writer_bounds WHERE device=?", [.text(id)])
                if let ts = lower[id] {
                    try db.run("INSERT INTO usage_writer_bounds VALUES (?,?)", [.text(id), .int(ts)])
                }
                try db.run("UPDATE usage_remote_events AS e SET winner=\(Self.eligible) WHERE native_id IS NULL AND device=?", [.text(id)])
            }

            var replacements = bounds?.legacyUpper ?? [:]
            for owner in devices.keys where bounds == nil {
                if let replacement = try visible(owner: owner, collection: "device").first?["replaces"],
                   let via = replacement["via"]?.text,
                   let hour = replacement["hour"]?.text,
                   let date = try? Date(hour, strategy: .iso8601) {
                    let timestamp = Int64(date.timeIntervalSince1970)
                    replacements[via] = min(replacements[via] ?? timestamp, timestamp)
                }
            }
            let stored = try db.all("SELECT via,ts FROM usage_replacements")
            let oldReplacements = Dictionary(uniqueKeysWithValues: stored.compactMap { row -> (String, Int64)? in
                guard let via = row[0].text, let ts = row[1].int else { return nil }
                return (via, ts)
            })
            for via in Set(oldReplacements.keys).union(replacements.keys) where oldReplacements[via] != replacements[via] {
                changed = true
                try Self.markSlots(db, where: "via=?", [.text(via)])
                try db.run("INSERT OR IGNORE INTO usage_dirty SELECT native_id FROM usage_remote_events WHERE via=? AND native_id IS NOT NULL", [.text(via)])
                try db.run("DELETE FROM usage_replacements WHERE via=?", [.text(via)])
                if let timestamp = replacements[via] {
                    try db.run("INSERT INTO usage_replacements VALUES (?,?)", [.text(via), .int(timestamp)])
                }
                try db.run("UPDATE usage_remote_events AS e SET winner=\(Self.eligible) WHERE native_id IS NULL AND via=?", [.text(via)])
            }

            let published = try usesPublishedUsage(local: local)
            let mode = published ? local : ""
            if try metadata("usage_published_mode")?.text != mode {
                try db.run("INSERT OR IGNORE INTO usage_dirty SELECT native_id FROM usage_remote_events WHERE native_id IS NOT NULL")
                try Self.markSlots(db, where: "device=?", [.text(local)])
                try setMetadata("usage_published_mode", .string(mode))
                changed = true
            }
            try db.run("""
                UPDATE usage_remote_events AS e SET winner=\(published ? Self.eligible : "0")
                WHERE device=? AND native_id IS NULL
                  AND ts/\(Self.slotSize)*\(Self.slotSize) IN (SELECT ts FROM usage_slot_dirty)
                """, [.text(local)])
            if !published, let identityBatch {
                changed = true
                try Self.replaceLocalIDs(identityBatch, floors: floors, retention: retention, db: db)
            }

            let expired = try db.all("SELECT 1 FROM usage_remote_events WHERE ts<? LIMIT 1", [.int(retention)])
            if !expired.isEmpty {
                changed = true
                try Self.markSlots(db, where: "ts<?", [.int(retention)])
                try db.run("""
                    INSERT OR IGNORE INTO usage_dirty SELECT native_id FROM usage_remote_events
                    WHERE ts<? AND native_id IS NOT NULL
                    """, [.int(retention)])
                try db.run("DELETE FROM usage_remote_events WHERE ts<?", [.int(retention)])
            }

            if changed {
                let predecessor = try metadata("usage_authority_index_generation")?.text
                let generation = UUID().uuidString
                try setMetadata("usage_authority_index_generation", .string(generation))
                try Self.markSlots(db, where: "native_id IN (SELECT id FROM usage_dirty)")
                // Old slots are marked before deletion, new slots after
                // insertion, and every surviving rival of a dirty ID above.
                if recordAuthorityRetention, let predecessor,
                   let first = try db.all("SELECT MIN(ts) FROM usage_slot_dirty").first?.first?.int {
                    try setMetadata("usage_selection_delta", .object([
                        "from": .string(predecessor), "to": .string(generation), "first": .int(first)
                    ]))
                }
                try Self.chooseWinners(db, unpublishedLocal: published ? nil : local)
            }
            if recordAuthorityRetention || !expired.isEmpty {
                let recorded = try metadata("usage_index_retention_start")?.number
                if recorded == nil || retention > (recorded ?? .min) {
                    try setMetadata("usage_index_retention_start", .int(retention))
                }
            }
            let coldSlots = try metadata("usage_slots_v1") == nil
            if changed || coldSlots {
                try Self.rebuildUsageSlots(db, all: coldSlots)
                if coldSlots { try setMetadata("usage_slots_v1", .bool(true)) }
            }
        }
        return changed
    }

    func costContribution(now: Date, calendar: Calendar, scope: SyncUsageAttachment?,
                          excludingMirrorsOf probeIDs: Set<String>) throws -> DeviceSyncCostContribution {
        let db = try db()
        if let scope, scope.authoritative {
            return try SyncCostAuthority.contribution(db, scope: scope, calendar: calendar, now: now)
        }
        var builders: [String: [ToolType: RemoteCostSnapshotBuilder]] = [:]
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let cutoff = Int64(now.timeIntervalSince1970.rounded(.up))
        let firstToday = Int64(calendar.startOfDay(for: now).timeIntervalSince1970)
        let slot = Self.slotSize
        let fullCutoff = cutoff / slot * slot

        func add(_ device: String, _ tool: ToolType, _ date: Date, _ model: String?,
                 _ count: Int64, _ tokens: Int64, _ micros: Int64, dailyOnly: Bool) {
            builders[device, default: [:]][tool,
                default: RemoteCostSnapshotBuilder(tool: tool, now: now, calendar: calendar)].add(
                    occurredAt: date, model: model, tokens: Int(tokens), costUSD: Double(micros) / 1_000_000,
                    requestCount: Int(count), dailyOnly: dailyOnly)
        }

        if let scope {
            // Complete materialized slots reuse the same winners as the Usage
            // dashboard. The open edge uses actual request timestamps.
            try db.rows("""
                SELECT device,tool,ts,model,SUM(requests),
                       SUM(fresh_input+output+cache_read+cache_creation),COALESCE(SUM(cost_micros),0)
                  FROM usage_remote_slots WHERE ts<? GROUP BY device,tool,ts,model
                UNION ALL
                SELECT device,tool,ts,model,COUNT(*),
                       SUM(fresh_input+output+cache_read+cache_creation),COALESCE(SUM(cost_micros),0)
                  FROM usage_remote_events WHERE winner=1 AND ts>=? AND ts<? AND COALESCE(status,'')!='failed'
                GROUP BY device,tool,ts,model
                ORDER BY 1,2,3,4
                """, [.int(fullCutoff), .int(fullCutoff), .int(cutoff)]) { row in
                guard let device = row[0].text, let tool = row[1].text.flatMap(ToolType.init(rawValue:)),
                      let time = row[2].int, let count = row[4].int, let tokens = row[5].int, let micros = row[6].int
                else { return }
                add(device, tool, Date(timeIntervalSince1970: Double(time)), row[3].text, count, tokens, micros, dailyOnly: false)
            }
            try db.rows("""
                SELECT device,tool,day,model,requests,fresh_input+output+cache_read+cache_creation,cost_micros
                  FROM usage_legacy_residual_v2 WHERE requests>0 OR cost_micros>0 OR fresh_input+output+cache_read+cache_creation>0
                 ORDER BY device,tool,day,model
                """, []) { row in
                guard let device = row[0].text, !scope.excludedLegacyDevices.contains(device),
                      let tool = row[1].text.flatMap(ToolType.init(rawValue:)),
                      let date = row[2].text.flatMap(formatter.date(from:)),
                      date.timeIntervalSince1970 < Double(firstToday),
                      let count = row[4].int, let tokens = row[5].int, let micros = row[6].int else { return }
                add(device, tool, date, row[3].text, count, tokens, micros, dailyOnly: true)
            }
            for device in scope.devices.union([scope.localDevice]) where builders[device] == nil {
                builders[device] = [:]
            }
        } else {
            let local = try metadata("usage_published_mode")?.text
            try db.rows("""
                SELECT device,tool,ts,model,via,COUNT(*),
                       SUM(fresh_input+output+cache_read+cache_creation),COALESCE(SUM(cost_micros),0)
                  FROM usage_remote_events WHERE winner=1 AND ts<? AND COALESCE(status,'')!='failed'
                GROUP BY device,tool,ts,model,via
                ORDER BY device,tool,ts,model,via
                """, [.int(cutoff)]) { row in
                guard let device = row[0].text, device != local, let tool = row[1].text.flatMap(ToolType.init(rawValue:)),
                      let time = row[2].int, row[4].text.map({ !probeIDs.contains($0) }) ?? true,
                      let count = row[5].int, let tokens = row[6].int, let micros = row[7].int else { return }
                add(device, tool, Date(timeIntervalSince1970: Double(time)), row[3].text, count, tokens, micros, dailyOnly: false)
            }
        }
        let snapshots = builders.mapValues { $0.mapValues { $0.snapshot(sourceCount: 1) } }
        let total = scope.map { scope in
            let sources = snapshots.keys.sorted().filter { !scope.excludedDevices.contains($0) }
            let entries = Dictionary(grouping: sources.flatMap { snapshots[$0] ?? [:] }, by: \.key)
            return entries.mapValues { values in
                CostSnapshotAggregator.combinedSnapshot(tool: values[0].key, snapshots: values.map(\.value),
                                                        now: now, calendar: calendar)
            }
        }
        let replacements = try db.all("SELECT via,ts FROM usage_replacements")
        return DeviceSyncCostContribution(
            snapshots: snapshots,
            replacements: Dictionary(uniqueKeysWithValues: replacements.compactMap { row in
                guard let via = row[0].text, let ts = row[1].int else { return nil }
                return (via, Date(timeIntervalSince1970: Double(ts)))
            }), publishedTotal: total
        )
    }

    private static func clearRemoteUsageRows(_ db: SyncDatabase, owner: SyncDatabase.Value, key: Data? = nil) throws {
        let predicate = key == nil ? "device=?" : "device=? AND record_key=?"
        let bindings = [owner] + (key.map { [SyncDatabase.Value.bytes($0)] } ?? [])
        // The child may survive a missing parent table; there is no row to
        // fire clear_cursor_utc for in that case.
        for table in ["usage_cursor_utc", "usage_remote_events", "usage_legacy", "usage_coverage",
                      "usage_cost_days", "usage_cost_coverage", "usage_token_days", "usage_token_coverage"] {
            try db.run("DELETE FROM \(table) WHERE \(predicate)", bindings)
        }
    }

    private static func updateRemote(owner: String, kind: SyncDeviceKind, db: SyncDatabase) throws -> Bool {
        let ownerValue = SyncDatabase.Value.text(owner)
        let old = try db.all("SELECT head FROM usage_index_heads WHERE owner=?", [ownerValue]).first?.first?.int ?? 0
        guard let wire = try db.all("SELECT visible FROM streams WHERE collection='usage' AND owner=?", [ownerValue])
            .first?.first?.bytes else {
            guard old > 0 else { return false }
            try markSlots(db, where: "device=?", [ownerValue])
            try db.run("""
                INSERT OR IGNORE INTO usage_dirty SELECT native_id FROM usage_remote_events
                WHERE device=? AND native_id IS NOT NULL
                """, [ownerValue])
            try clearRemoteUsageRows(db, owner: ownerValue)
            try db.run("DELETE FROM usage_index_heads WHERE owner=?", [ownerValue])
            return true
        }
        let head = try SyncHead(SyncJSON.parse(wire))
        guard head.number > old else { return false }
        if old == 0 || head.base > old {
            try markSlots(db, where: "device=?", [ownerValue])
            try db.run("""
                INSERT OR IGNORE INTO usage_dirty SELECT native_id FROM usage_remote_events
                WHERE device=? AND native_id IS NOT NULL
                """, [ownerValue])
            try clearRemoteUsageRows(db, owner: ownerValue)
        }
        try db.rows("""
            SELECT key,payload FROM records WHERE phase=? AND collection='usage' AND owner=? AND head>?
            """, [.int(Phase.visible.rawValue), ownerValue, .int(old)]) { row in
            try Task.checkCancellation()
            guard let key = row[0].bytes else { return }
            let binding: [SyncDatabase.Value] = [ownerValue, .bytes(key)]
            try markSlots(db, where: "device=? AND record_key=?", binding)
            try db.run("""
                INSERT OR IGNORE INTO usage_dirty SELECT native_id FROM usage_remote_events
                WHERE device=? AND record_key=? AND native_id IS NOT NULL
                """, binding)
            try clearRemoteUsageRows(db, owner: ownerValue, key: key)
            guard let payload = row[1].bytes, let stored = try? SyncJSON.parse(payload) else { return }
            if kind == .full, stored["kind"] == .string(SyncTokenAuthority.coverageKind) {
                try db.run("INSERT OR REPLACE INTO usage_token_coverage VALUES (?,?)", binding)
                return
            }
            if kind == .full, stored["kind"] == .string(SyncTokenAuthority.kind) {
                try SyncTokenAuthority.index(stored, binding: binding, db: db)
                return
            }
            if kind == .full, stored["kind"] == .string(SyncCostAuthority.coverageKind) {
                try db.run("INSERT OR REPLACE INTO usage_cost_coverage VALUES (?,?)", binding)
                return
            }
            if kind == .full, stored["kind"] == .string(SyncCostAuthority.kind) {
                try SyncCostAuthority.index(stored, binding: binding, db: db)
                return
            }
            if stored["kind"] == .string("usage_coverage"), kind == .full {
                try db.run("INSERT OR REPLACE INTO usage_coverage VALUES (?,?)", binding)
                return
            }
            if stored["kind"] == .string("usage_legacy"), kind == .full {
                try Self.insertLegacy(stored, binding: binding, db: db)
                return
            }
            guard stored["kind"] == .string("usage_hour"), let wireID = stored["id"]?.text,
                  wireID.utf8.count <= 256, let parser = stored["parser"]?.number,
                  let harness = stored["harness"]?.text.flatMap(Harness.init(rawValue:)),
                  let events = stored["events"]?.items
            else { return }
            let via = stored["via"]?.text
            if let via, !SyncUsageIndexedEvent.validText(via, limit: 128) { return }
            let rank: Int64 = via == nil ? (kind == .full ? 0 : 1) : 2
            let sourceDays = Set(events.compactMap { $0["source_day"]?.text }).filter(SyncUsage.validDay)
            for (position, event) in events.enumerated() {
                guard let event = SyncUsageIndexedEvent(event, harness: harness, sourceDays: sourceDays) else { continue }
                try db.run("""
                    INSERT INTO usage_remote_events(
                        device,record_key,wire_id,rank,parser,position,via,native_id,tool,harness,ts,day,model,
                        session_id,status,project,service_tier,fresh_input,output,cache_read,cache_creation,cache_1h,
                        reported_cost,cost_micros,winner,source_day,basis_cost
                    ) VALUES (?,?,?,?,?,?,?,?,?,?,?,strftime('%Y-%m-%d',?,'unixepoch','localtime'),?,?,?,?,?,?,?,?,?,?,?,?,0,?,?)
                    """, binding + [.text(wireID), .int(rank), .int(parser), .int(Int64(position)), via.map(SyncDatabase.Value.text) ?? .null] +
                         event.values)
                if let id = event.nativeID {
                    try db.run("INSERT OR IGNORE INTO usage_dirty VALUES (?)", [.text(id)])
                }
            }
            try markSlots(db, where: "device=? AND record_key=?", binding)
            try db.run("""
                UPDATE usage_remote_events AS e SET winner=\(eligible)
                WHERE device=? AND record_key=? AND native_id IS NULL
                """, binding)
        }
        try db.run("INSERT OR REPLACE INTO usage_index_heads VALUES (?,?)", [ownerValue, .int(head.number)])
        return true
    }

    private static func replaceLocalIDs(_ ids: [SyncLocalUsageID], floors: [ToolType: Date],
                                        retention: Int64, db: SyncDatabase) throws {
        try db.run("DELETE FROM usage_local_stage")
        for value in ids {
            try db.run("INSERT OR REPLACE INTO usage_local_stage VALUES (?,?,?)",
                       [.text(value.id), .text(value.tool.rawValue), .int(value.timestamp)])
        }
        try db.run("""
            INSERT OR IGNORE INTO usage_dirty
            SELECT s.id FROM usage_local_stage AS s WHERE NOT EXISTS (SELECT 1 FROM usage_local_ids WHERE id=s.id)
            """)
        try db.run("""
            INSERT OR REPLACE INTO usage_local_ids
            SELECT s.* FROM usage_local_stage AS s
            WHERE NOT EXISTS (SELECT 1 FROM usage_local_ids WHERE id=s.id AND tool=s.tool AND ts=s.ts)
            """)
        for tool in ToolType.allCases {
            let floor = floors[tool].map { Int64($0.timeIntervalSince1970) } ?? retention
            let predicate = "tool=? AND (ts<? OR (ts>=? AND id NOT IN (SELECT id FROM usage_local_stage)))"
            let args: [SyncDatabase.Value] = [.text(tool.rawValue), .int(retention), .int(max(retention, floor))]
            try db.run("INSERT OR IGNORE INTO usage_dirty SELECT id FROM usage_local_ids WHERE \(predicate)", args)
            try db.run("DELETE FROM usage_local_ids WHERE \(predicate)", args)
        }
    }

    static func chooseWinners(_ db: SyncDatabase, unpublishedLocal: String?) throws {
        let fallback = unpublishedLocal == nil ? "" : """
            AND e.device!=?
            AND NOT EXISTS (SELECT 1 FROM usage_local_ids WHERE id=d.id)
            """
        let args = unpublishedLocal.map { [SyncDatabase.Value.text($0)] } ?? []
        try db.run("UPDATE usage_remote_events SET winner=0 WHERE native_id IN (SELECT id FROM usage_dirty) AND winner=1")
        try db.run("""
            UPDATE usage_remote_events SET winner=1 WHERE id IN (
                SELECT (SELECT e.id FROM usage_remote_events AS e
                        WHERE e.native_id=d.id
                          AND \(eligible) \(fallback)
                        ORDER BY \(usageWinnerOrder) LIMIT 1)
                FROM usage_dirty AS d
            )
            """, args)
    }

    private static func insertLegacy(_ record: SyncJSON, binding: [SyncDatabase.Value], db: SyncDatabase) throws {
        guard let day = record["day"]?.text, SyncUsage.validDay(day),
              let harness = record["harness"]?.text.flatMap(Harness.init(rawValue:)) else { return }
        let rows: [SyncJSON]
        if let models = record["models"] {
            guard let entries = models.items, entries.count <= 2048 else { return }
            rows = entries
        } else if let totals = record["totals"] {
            rows = [.array([.string("unknown")] + SyncUsage.legacyMetrics.map { totals[$0.text]?.number.map(SyncJSON.int) ?? .int(0) })]
        } else {
            return
        }
        for row in rows {
            guard let fields = row.items, fields.count == 10, let model = fields[0].text,
                  SyncUsage.validModel(model) else { continue }
            let metrics = fields.dropFirst().compactMap { $0.number }
            guard metrics.count == 9, metrics.allSatisfy({ (0...10_000_000_000_000).contains($0) }),
                  metrics[0] <= 100_000_000, metrics[7] <= metrics[0], metrics[5] <= metrics[4] else { continue }
            let toolTotal = record["tool_total"] == .bool(true) && rows.count == 1 && model == "unknown"
                && metrics[0] == 0 && metrics[2...5].allSatisfy { $0 == 0 } && metrics[7] == 0 && metrics[8] == 0
            try db.run("""
                INSERT OR IGNORE INTO usage_legacy VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """, binding + [.text(day), .text(harness.ledgerTool.rawValue), .text(harness.rawValue), .text(model)]
                    + [0,1,2,3,4,6,7,8].map { .int(metrics[$0]) } + [.int(toolTotal ? 1 : 0)])
        }
    }

}

private struct SyncUsageIndexedEvent {
    typealias Value = SyncDatabase.Value
    let nativeID: String?
    let values: [Value]

    static func validText(_ text: String, limit: Int) -> Bool {
        !text.isEmpty && text.utf8.count <= limit &&
            !text.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
            })
    }

    init?(_ event: SyncJSON, harness: Harness, sourceDays: Set<String>) {
        let tokenLimit: Int64 = 1_000_000_000
        guard let timestamp = event["t"]?.number,
              (0...253_402_214_399).contains(timestamp),
              let model = event["m"]?.text, Self.validText(model, limit: 256),
              !model.hasPrefix("/"), !model.contains("\\"),
              model.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains),
              let input = try? event["in"]?.integer(0, tokenLimit),
              let output = try? event["out"]?.integer(0, tokenLimit),
              let cr = try? event["cr"]?.integer(0, tokenLimit),
              let cw = try? event["cw"]?.integer(0, tokenLimit),
              let long = try? event["cw1h"]?.integer(0, cw)
        else { return nil }
        let tool = harness.ledgerTool
        func text(_ key: String, limit: Int) -> String? {
            guard let value = event[key]?.text, Self.validText(value, limit: limit) else { return nil }
            return value
        }
        let reported = event["cost"]?.number.flatMap { (0...Self.maximumCost).contains($0) ? $0 : nil }
        if let cost = event["cost"], cost != .null, reported == nil { return nil }
        let tier = text("tier", limit: 128)
        let status = text("status", limit: 16).flatMap(UsageRequestStatus.init(rawValue:))
        let project = text("project", limit: 4096).flatMap { $0.hasPrefix("/") ? $0 : nil }
        let session = text("s", limit: 256).flatMap { $0.contains("/") ? nil : $0 }
        let cost = reported ?? SyncUsage.estimateCost(event["est"])
        let basis = event["basis"].map { $0.number.flatMap { (0...SyncUsage.maximumCost).contains($0) ? $0 : nil } }
            ?? cost
        let sourceDay = event["source_day"]?.text.flatMap { sourceDays.contains($0) ? $0 : nil }
        nativeID = text("id", limit: 43)
        values = [
            nativeID.map(Value.text) ?? .null, .text(tool.rawValue), .text(harness.rawValue), .int(timestamp),
            .int(timestamp), .text(model), session.map(Value.text) ?? .null, status.map { .text($0.rawValue) } ?? .null,
            project.map(Value.text) ?? .null, tier.map(Value.text) ?? .null, .int(input), .int(output), .int(cr),
            .int(cw), .int(long), reported.map(Value.int) ?? .null, cost.map(Value.int) ?? .null,
            sourceDay.map(Value.text) ?? .null, basis.map(Value.int) ?? .null
        ]
    }

    private static let maximumCost: Int64 = 10_000_000_000

}
