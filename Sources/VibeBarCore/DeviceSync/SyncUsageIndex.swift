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
}

extension SyncStore {
    static let usageIndexSchema = """
        CREATE TABLE IF NOT EXISTS usage_index_heads (owner TEXT PRIMARY KEY, head INTEGER NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS usage_local_ids (
            id TEXT PRIMARY KEY, tool TEXT NOT NULL, ts INTEGER NOT NULL
        ) WITHOUT ROWID;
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
            winner INTEGER NOT NULL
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
        CREATE TEMP TABLE IF NOT EXISTS usage_slot_dirty (ts INTEGER PRIMARY KEY) WITHOUT ROWID;
        CREATE TEMP TABLE IF NOT EXISTS usage_dirty (id TEXT PRIMARY KEY) WITHOUT ROWID;
        CREATE TEMP TABLE IF NOT EXISTS usage_local_stage (id TEXT PRIMARY KEY, tool TEXT NOT NULL, ts INTEGER NOT NULL) WITHOUT ROWID;
        """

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

    private static let eligible = """
        NOT EXISTS (SELECT 1 FROM usage_replacements AS r WHERE r.via=e.via AND e.ts>=r.ts)
        """

    func updateUsageIndex(local: String, devices: [String: SyncDeviceKind],
                          identityBatch: [SyncLocalUsageID]?, floors: [ToolType: Date],
                          pricingRevision: String?, now: Date) throws -> Bool {
        let db = try db()
        let retention = Int64(now.timeIntervalSince1970) - 400 * 86_400
        let owners = devices.filter { $0.key != local }
        var changed = false
        try db.transaction {
            try db.run("DELETE FROM usage_dirty")
            try db.run("DELETE FROM usage_slot_dirty")
            for (owner, kind) in owners {
                try Task.checkCancellation()
                if try Self.updateRemote(owner: owner, kind: kind, db: db) { changed = true }
            }

            var replacements: [String: Int64] = [:]
            for owner in devices.keys {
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

            if let identityBatch {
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

            if let pricingRevision, try metadata("usage_index_pricing") != .string(pricingRevision) {
                try Self.reprice(db)
                try Self.markSlots(db, where: "reported_cost IS NULL AND winner=1")
                try setMetadata("usage_index_pricing", .string(pricingRevision))
                changed = true
            }
            if changed {
                try Self.markSlots(db, where: "native_id IN (SELECT id FROM usage_dirty)")
                try Self.chooseWinners(db)
            }
            let coldSlots = try metadata("usage_slots_v1") == nil
            if changed || coldSlots {
                try Self.rebuildUsageSlots(db, all: coldSlots)
                if coldSlots { try setMetadata("usage_slots_v1", .bool(true)) }
            }
        }
        return changed
    }

    func costContribution(now: Date, excludingMirrorsOf probeIDs: Set<String>) throws -> DeviceSyncCostContribution {
        let db = try db()
        let rows = try db.all("""
            SELECT device,tool,ts,model,via,COUNT(*),
                   SUM(fresh_input+output+cache_read+cache_creation),COALESCE(SUM(cost_micros),0)
            FROM usage_remote_events WHERE winner=1 AND ts<=? AND COALESCE(status,'')!='failed'
            GROUP BY device,tool,ts,model,via
            """, [.int(Int64(now.timeIntervalSince1970))])
        var builders: [String: [ToolType: RemoteCostSnapshotBuilder]] = [:]
        for row in rows {
            guard let device = row[0].text, let tool = row[1].text.flatMap(ToolType.init(rawValue:)),
                  let time = row[2].int, row[4].text.map({ !probeIDs.contains($0) }) ?? true,
                  let count = row[5].int, let tokens = row[6].int, let micros = row[7].int
            else { continue }
            builders[device, default: [:]][tool, default: RemoteCostSnapshotBuilder(tool: tool, now: now)].add(
                occurredAt: Date(timeIntervalSince1970: Double(time)), model: row[3].text,
                tokens: Int(tokens), costUSD: Double(micros) / 1_000_000, requestCount: Int(count)
            )
        }
        let replacements = try db.all("SELECT via,ts FROM usage_replacements")
        return DeviceSyncCostContribution(
            snapshots: builders.mapValues { $0.mapValues { $0.snapshot(sourceCount: 1) } },
            replacements: Dictionary(uniqueKeysWithValues: replacements.compactMap { row in
                guard let via = row[0].text, let ts = row[1].int else { return nil }
                return (via, Date(timeIntervalSince1970: Double(ts)))
            })
        )
    }

    private static func updateRemote(owner: String, kind: SyncDeviceKind, db: SyncDatabase) throws -> Bool {
        let ownerValue = SyncDatabase.Value.text(owner)
        let old = try db.all("SELECT head FROM usage_index_heads WHERE owner=?", [ownerValue]).first?.first?.int ?? 0
        guard let wire = try db.all("SELECT visible FROM streams WHERE collection='usage' AND owner=?", [ownerValue])
            .first?.first?.bytes else { return false }
        let head = try SyncHead(SyncJSON.parse(wire))
        guard head.number > old else { return false }
        if head.base > old {
            try markSlots(db, where: "device=?", [ownerValue])
            try db.run("""
                INSERT OR IGNORE INTO usage_dirty SELECT native_id FROM usage_remote_events
                WHERE device=? AND native_id IS NOT NULL
                """, [ownerValue])
            try db.run("DELETE FROM usage_remote_events WHERE device=?", [ownerValue])
        }
        let rows = try db.all("""
            SELECT key,payload FROM records WHERE phase=? AND collection='usage' AND owner=? AND head>?
            """, [.int(Phase.visible.rawValue), ownerValue, .int(old)])
        for row in rows {
            try Task.checkCancellation()
            guard let key = row[0].bytes else { continue }
            let binding: [SyncDatabase.Value] = [ownerValue, .bytes(key)]
            try markSlots(db, where: "device=? AND record_key=?", binding)
            try db.run("""
                INSERT OR IGNORE INTO usage_dirty SELECT native_id FROM usage_remote_events
                WHERE device=? AND record_key=? AND native_id IS NOT NULL
                """, binding)
            try db.run("DELETE FROM usage_remote_events WHERE device=? AND record_key=?", binding)
            guard let payload = row[1].bytes, let stored = try? SyncJSON.parse(payload),
                  stored["kind"] == .string("usage_hour"), let wireID = stored["id"]?.text,
                  wireID.utf8.count <= 256, let parser = stored["parser"]?.number,
                  let harness = stored["harness"]?.text.flatMap(Harness.init(rawValue:)),
                  let events = stored["events"]?.items
            else { continue }
            let via = stored["via"]?.text
            if let via, !SyncUsageIndexedEvent.validText(via, limit: 128) { continue }
            let rank: Int64 = via == nil ? (kind == .full ? 0 : 1) : 2
            for (position, event) in events.enumerated() {
                guard let event = SyncUsageIndexedEvent(event, harness: harness) else { continue }
                try db.run("""
                    INSERT INTO usage_remote_events(
                        device,record_key,wire_id,rank,parser,position,via,native_id,tool,harness,ts,day,model,
                        session_id,status,project,service_tier,fresh_input,output,cache_read,cache_creation,cache_1h,
                        reported_cost,cost_micros,winner
                    ) VALUES (?,?,?,?,?,?,?,?,?,?,?,strftime('%Y-%m-%d',?,'unixepoch','localtime'),?,?,?,?,?,?,?,?,?,?,?,?,0)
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

    private static func chooseWinners(_ db: SyncDatabase) throws {
        try db.run("UPDATE usage_remote_events SET winner=0 WHERE native_id IN (SELECT id FROM usage_dirty) AND winner=1")
        try db.run("""
            UPDATE usage_remote_events SET winner=1 WHERE id IN (
                SELECT (SELECT e.id FROM usage_remote_events AS e
                        WHERE e.native_id=d.id AND \(eligible)
                        ORDER BY e.rank,e.parser DESC,e.device,e.wire_id DESC,e.position DESC,e.record_key LIMIT 1)
                FROM usage_dirty AS d WHERE NOT EXISTS (SELECT 1 FROM usage_local_ids WHERE id=d.id)
            )
            """)
    }

    private static func reprice(_ db: SyncDatabase) throws {
        var last: Int64 = 0
        while true {
            try Task.checkCancellation()
            let rows = try db.all("""
                SELECT id,tool,model,fresh_input,output,cache_read,cache_creation,cache_1h,service_tier,cost_micros
                FROM usage_remote_events WHERE id>? AND reported_cost IS NULL ORDER BY id LIMIT 1000
                """, [.int(last)])
            guard !rows.isEmpty else { return }
            for row in rows {
                guard let id = row[0].int else { continue }
                last = id
                guard let tool = row[1].text.flatMap(ToolType.init(rawValue:)), let model = row[2].text,
                      let input = row[3].int, let output = row[4].int, let cr = row[5].int,
                      let cw = row[6].int, let long = row[7].int else { continue }
                let cost = SyncUsageIndexedEvent.price(tool: tool, model: model, input: input, output: output,
                                                      cr: cr, cw: cw, long: long, tier: row[8].text)
                if cost != row[9].int {
                    try db.run("UPDATE usage_remote_events SET cost_micros=? WHERE id=?", [cost.map(SyncDatabase.Value.int) ?? .null, .int(id)])
                }
            }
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

    init?(_ event: SyncJSON, harness: Harness) {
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
        let cost = reported ?? Self.price(tool: tool, model: model, input: input, output: output, cr: cr, cw: cw,
                                         long: long, tier: tier)
        nativeID = text("id", limit: 43)
        values = [
            nativeID.map(Value.text) ?? .null, .text(tool.rawValue), .text(harness.rawValue), .int(timestamp),
            .int(timestamp), .text(model), session.map(Value.text) ?? .null, status.map { .text($0.rawValue) } ?? .null,
            project.map(Value.text) ?? .null, tier.map(Value.text) ?? .null, .int(input), .int(output), .int(cr),
            .int(cw), .int(long), reported.map(Value.int) ?? .null, cost.map(Value.int) ?? .null
        ]
    }

    private static let maximumCost: Int64 = 10_000_000_000

    static func price(tool: ToolType, model: String, input: Int64, output: Int64, cr: Int64, cw: Int64,
                      long: Int64, tier: String?) -> Int64? {
        UsageEventLedger.syncCostMicros(tool: tool, model: model, freshInput: input, output: output,
                                      cacheRead: cr, cacheCreation: cw, cacheCreation1h: long, serviceTier: tier)
            .flatMap { (0...maximumCost).contains($0) ? $0 : nil }
    }
}
