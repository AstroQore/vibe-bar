import Foundation

/// The local request ledger's civil-day token total, independent of cost snapshots.
struct SyncLedgerTokenDay: Sendable {
    let tool: ToolType
    let day: String
    let tokens: Int64
}

enum SyncTokenAuthority {
    static let kind = "usage_token_day"
    static let coverageKind = "usage_token_coverage"
    static let coverageID = "coverage/tokens"
    static let prefix = "tokens/"
    static let coverage = SyncMutation(identifier: coverageID, payload: .object([
        "schema": .int(1), "kind": .string(coverageKind), "id": .string(coverageID)
    ]))

    static func record(_ day: SyncLedgerTokenDay, early: Bool) -> SyncMutation {
        let id = "\(prefix)\(day.tool.rawValue)/\(day.day)"
        return .init(identifier: id, payload: .object([
            "schema": .int(1), "kind": .string(kind), "id": .string(id), "tool": .string(day.tool.rawValue),
            "day": .string(day.day), "tokens": .int(day.tokens), "early": .bool(early)
        ]))
    }

    static func validate(_ value: SyncJSON) -> SyncJSON? {
        guard value["schema"] == .int(1) else { return nil }
        if value["kind"] == .string(coverageKind) {
            return value["id"] == .string(coverageID) ? coverage.payload : nil
        }
        guard value["kind"] == .string(kind),
              let tool = value["tool"]?.text.flatMap(ToolType.init(rawValue:)),
              let day = value["day"]?.text, SyncUsage.validDay(day),
              let tokens = value["tokens"]?.number, (0...10_000_000_000_000).contains(tokens),
              value["early"]?.boolean != nil,
              value["id"] == .string("\(prefix)\(tool.rawValue)/\(day)") else { return nil }
        return record(.init(tool: tool, day: day, tokens: tokens), early: value["early"]?.boolean == true).payload
    }

    static let schema = """
        CREATE TABLE IF NOT EXISTS usage_token_coverage (
            device TEXT PRIMARY KEY, record_key BLOB NOT NULL
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS usage_token_days (
            device TEXT NOT NULL, record_key BLOB NOT NULL, tool TEXT NOT NULL, day TEXT NOT NULL,
            tokens INTEGER NOT NULL, early INTEGER NOT NULL,
            PRIMARY KEY(device,record_key)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS usage_token_day ON usage_token_days(device,tool,day);
        CREATE VIEW IF NOT EXISTS usage_token_adjusted AS
        WITH ranked AS (
            SELECT e.device,e.tool,e.source_day,e.fresh_input+e.output+e.cache_read+e.cache_creation AS tokens,
                   ROW_NUMBER() OVER (
                       PARTITION BY e.device,e.native_id
                       ORDER BY e.rank,e.parser DESC,e.wire_id DESC,e.position DESC,e.record_key
                   ) AS copy
              FROM usage_remote_events e
             WHERE e.native_id IS NOT NULL AND e.winner=0 AND e.via IS NULL
               AND EXISTS (
                   SELECT 1 FROM usage_remote_events w
                   JOIN usage_token_coverage ready ON ready.device=w.device
                   JOIN usage_token_days day ON day.device=w.device AND day.tool=w.tool AND day.day=w.source_day
                   WHERE w.native_id=e.native_id AND w.winner=1 AND w.device<>e.device AND w.via IS NULL
               )
        ), losses AS (
            SELECT device,tool,source_day,SUM(tokens) AS tokens
              FROM ranked WHERE copy=1 GROUP BY device,tool,source_day
        )
        SELECT a.device,a.tool,a.day,a.early,MAX(0,a.tokens-COALESCE(l.tokens,0)) AS tokens
          FROM usage_token_days a JOIN usage_token_coverage ready ON ready.device=a.device
          LEFT JOIN losses l ON l.device=a.device AND l.tool=a.tool AND l.source_day=a.day;
        """

    static func index(_ value: SyncJSON, binding: [SyncDatabase.Value], db: SyncDatabase) throws {
        guard let value = validate(value), let tool = value["tool"]?.text,
              let day = value["day"]?.text, let tokens = value["tokens"]?.number else { return }
        try db.run("INSERT INTO usage_token_days VALUES (?,?,?,?,?,?)",
                   binding + [.text(tool), .text(day), .int(tokens), .int(value["early"]?.boolean == true ? 1 : 0)])
    }

    static func table(_ ids: Set<String>, excludingEarly: Set<String>, schema: String = "device_usage.") -> String {
        // Inputs are verified workspace UUIDs.
        let selected = ids.sorted().map { "'\($0)'" }.joined(separator: ",")
        let excluded = excludingEarly.sorted().map { "'\($0)'" }.joined(separator: ",")
        // Dashboard days cover products across devices. Use the same
        // reconciled rows as the chart rather than adding device exports.
        let costs = SyncCostAuthority.table(ids, excludingEarly: excludingEarly, schema: schema)
        return """
            (WITH chart_days AS (
                SELECT DISTINCT tool,day FROM \(schema)usage_cost_days
                 WHERE account GLOB 'gx-*' AND device IN (\(selected))
                   AND (early=0 OR device NOT IN (\(excluded)))
             )
             SELECT t.device,t.tool,t.day,t.early,t.tokens FROM \(schema)usage_token_adjusted t
              WHERE t.device IN (\(selected)) AND (t.early=0 OR t.device NOT IN (\(excluded)))
                AND NOT EXISTS (SELECT 1 FROM chart_days d WHERE d.day=t.day AND d.tool=t.tool)
             UNION ALL
             SELECT c.device,c.tool,c.day,c.early,c.tokens FROM \(costs) c
              JOIN chart_days d ON c.tool=d.tool AND c.day=d.day)
            """
    }

    static func days(_ db: SyncDatabase, devices: Set<String>, excludingEarly: Set<String>,
                     formatter: DateFormatter) throws -> [ToolType: [Date: Int64]]? {
        let ready = Set(try db.all("SELECT device FROM usage_token_coverage").compactMap { $0[0].text })
        guard !devices.isEmpty, devices.isSubset(of: ready) else { return nil }
        let source = table(devices, excludingEarly: excludingEarly, schema: "")
        var totals: [ToolType: [Date: Int64]] = [:]
        try db.rows("SELECT tool,day,SUM(tokens) FROM \(source) GROUP BY tool,day", []) { row in
            guard let tool = row[0].text.flatMap(ToolType.init(rawValue:)),
                  let date = row[1].text.flatMap(formatter.date(from:)), let tokens = row[2].int else { return }
            totals[tool, default: [:]][date] = tokens
        }
        return totals
    }
}
