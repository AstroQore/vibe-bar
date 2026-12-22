import Foundation

extension SyncTokenAuthority {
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
        CREATE TABLE IF NOT EXISTS usage_cursor_utc (
            device TEXT NOT NULL, record_key BLOB NOT NULL, day TEXT NOT NULL,
            previous_utc INTEGER NOT NULL, next_utc INTEGER NOT NULL,
            PRIMARY KEY(device,record_key)
        ) WITHOUT ROWID;
        CREATE TRIGGER IF NOT EXISTS clear_cursor_utc AFTER DELETE ON usage_token_days
        WHEN OLD.tool='cursor' BEGIN
            DELETE FROM usage_cursor_utc WHERE device=OLD.device AND record_key=OLD.record_key;
        END;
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
        if tool == "cursor", value["previous_utc"] != nil || value["next_utc"] != nil {
            try db.run("INSERT INTO usage_cursor_utc VALUES (?,?,?,?,?)", binding + [
                .text(day), .int(value["previous_utc"]?.number ?? 0), .int(value["next_utc"]?.number ?? 0)])
        }
    }

    static func table(_ ids: Set<String>, excludingEarly: Set<String>, schema: String = "device_usage.") -> String {
        // Reconcile against the independent ledger, including when the
        // scanner has not yet published a cost snapshot for this day.
        let source = SyncCostAuthority.table(ids, excludingEarly: excludingEarly, schema: schema, ledger: true)
        return "(SELECT device,tool,day,early,tokens FROM \(source))"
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
