import Foundation

/// The device's established cost snapshots, before any peer contribution.
public struct DeviceSyncLocalCost: Sendable, Equatable {
    var dashboard: [GrokDashboardUsage] = []
    public let revision: UInt64
    public let snapshots: [ToolType: CostSnapshot]

    public init(revision: UInt64, snapshots: [ToolType: CostSnapshot]) {
        self.revision = revision
        self.snapshots = snapshots
    }
}

enum SyncCostAuthority {
    static let kind = "usage_cost_day"
    static let coverageKind = "usage_cost_coverage"
    static let coverageID = "coverage/cost"
    static let prefix = "cost/"
    static let coverage = SyncMutation(identifier: coverageID, payload: .object([
        "schema": .int(1), "kind": .string(coverageKind), "id": .string(coverageID)
    ]))
    private static let limit: Int64 = 10_000_000_000_000

    static func records(_ local: DeviceSyncLocalCost, calendar: Calendar, now: Date) -> [SyncMutation] {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let today = calendar.startOfDay(for: now)
        let recent = calendar.date(byAdding: .day, value: -(UsageEventLedger.defaultDetailDays - 1), to: today) ?? today
        var records: [SyncMutation] = []
        for tool in local.snapshots.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let snapshot = local.snapshots[tool], tool.supportsTokenCost else { continue }
            let accountDays = tool == .cursor ? snapshot.cursorAccountDays : nil
            let sources = accountDays.map { lanes in lanes.keys.sorted().map { ($0, lanes[$0] ?? []) } }
            for (account, points) in sources ?? [("", snapshot.dailyHistory)] {
                for point in points where point.date <= now {
                    let start = calendar.startOfDay(for: point.date)
                    let day = formatter.string(from: start)
                    guard let cost = micros(point.costUSD), (0...limit).contains(Int64(point.totalTokens)) else { continue }
                    let id = identifier(tool: tool, day: day, account: account)
                    // The dashboard's model breakdown is account-aggregate.
                    // Preserve model evidence only on the matching aggregate.
                    var remainingCost = cost
                    var remainingTokens = Int64(point.totalTokens)
                    var models: [SyncJSON] = []
                    if account.isEmpty {
                        for model in snapshot.dailyModelBreakdown[start, default: []].prefix(20) {
                            guard SyncUsage.validModel(model.modelName), let price = micros(model.costUSD),
                                  model.totalTokens >= 0 else { continue }
                            let tokens = min(remainingTokens, Int64(model.totalTokens))
                            let amount = min(remainingCost, price)
                            remainingTokens -= tokens
                            remainingCost -= amount
                            models.append(.array([.string(model.modelName), .int(tokens), .int(amount)]))
                        }
                    }
                    records.append(.init(identifier: id, payload: .object([
                        "schema": .int(1), "kind": .string(kind), "id": .string(id),
                        "tool": .string(tool.rawValue), "day": .string(day), "early": .bool(start < recent),
                        "tokens": .int(Int64(point.totalTokens)), "micros": .int(cost), "models": .array(models),
                        "account": account.isEmpty ? .null : .string(account)
                    ])))
                }
            }
        }
        for row in local.dashboard where row.tokens > 0 {
            guard let date = formatter.date(from: row.day), date <= now else { continue }
            let product = row.product.replacingOccurrences(of: " ", with: "-")
            let account = "gx-" + row.workspace + "-" + product
            let id = identifier(tool: row.tool, day: row.day, account: account)
            records.append(.init(identifier: id, payload: .object([
                "schema": .int(1), "kind": .string(kind), "id": .string(id),
                "tool": .string(row.tool.rawValue), "day": .string(row.day), "early": .bool(date < recent),
                "tokens": .int(row.tokens), "micros": .int(0), "account": .string(account),
                "models": .array([.array([.string(row.product), .int(row.tokens), .int(0)])])
            ])))
        }
        return records.sorted { $0.identifier < $1.identifier }
    }

    static func micros(_ usd: Double) -> Int64? {
        Int64(exactly: (usd * 1_000_000).rounded()).flatMap { (0...limit).contains($0) ? $0 : nil }
    }

    private static func identifier(tool: ToolType, day: String, account: String) -> String {
        "\(prefix)\(tool.rawValue)/\(day)" + (account.isEmpty ? "" : "/\(account)")
    }

    static func validate(_ value: SyncJSON) -> SyncJSON? {
        if value["kind"] == .string(coverageKind) {
            return value["id"] == .string(coverageID) && value["schema"] == .int(1) ? coverage.payload : nil
        }
        guard value["kind"] == .string(kind), value["schema"] == .int(1),
              let tool = value["tool"]?.text.flatMap(ToolType.init(rawValue:)), tool.supportsTokenCost,
              let day = value["day"]?.text, SyncUsage.validDay(day),
              value["early"]?.boolean != nil,
              let tokens = value["tokens"]?.number, (0...limit).contains(tokens),
              let cost = value["micros"]?.number, (0...limit).contains(cost) else { return nil }
        let account = value["account"]?.text ?? ""
        if !account.isEmpty {
            guard tool == .cursor || (tool == .grok && account.hasPrefix("gx-")), account.utf8.count <= 96,
                  account.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                      || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        }
        return value["id"] == .string(identifier(tool: tool, day: day, account: account)) ? value : nil
    }
}

extension SyncCostAuthority {
    static let projectionSchema = """
        CREATE INDEX IF NOT EXISTS usage_cost_losers ON usage_remote_events(device,source_day,tool,native_id)
            WHERE native_id IS NOT NULL AND winner=0 AND via IS NULL;
        CREATE VIEW IF NOT EXISTS usage_cost_adjusted AS
        WITH candidates AS (
            SELECT e.device,e.tool,e.source_day,e.model,e.fresh_input+e.output+e.cache_read+e.cache_creation AS tokens,
                   COALESCE(e.basis_cost,0) AS micros,
                   ROW_NUMBER() OVER (
                       PARTITION BY e.device,e.native_id
                       ORDER BY e.rank,e.parser DESC,e.wire_id DESC,e.position DESC,e.record_key
                   ) AS copy
              FROM usage_remote_events e
             WHERE e.native_id IS NOT NULL AND e.winner=0 AND e.via IS NULL AND COALESCE(e.status,'')!='failed'
               AND EXISTS (
                   SELECT 1 FROM usage_remote_events w
                   JOIN usage_cost_coverage ready ON ready.device=w.device
                   JOIN usage_cost_days day ON day.device=w.device AND day.tool=w.tool AND day.day=w.source_day
                   WHERE w.native_id=e.native_id AND w.winner=1 AND w.device<>e.device
                     AND w.via IS NULL AND COALESCE(w.status,'')!='failed'
               )
        ), by_model AS (
            SELECT device,tool,source_day,model,SUM(tokens) AS tokens,SUM(micros) AS micros
              FROM candidates WHERE copy=1 GROUP BY device,tool,source_day,model
        ), losses AS (
            SELECT device,tool,source_day,SUM(tokens) AS tokens,SUM(micros) AS micros,
                   json_group_object(model,json_array(tokens,micros)) AS models
              FROM by_model GROUP BY device,tool,source_day
        )
        SELECT a.device,a.tool,a.day,a.early,a.models,a.account,l.models AS model_losses,
               MAX(0,a.tokens-COALESCE(l.tokens,0)) AS tokens,
               MAX(0,a.micros-COALESCE(l.micros,0)) AS micros
          FROM usage_cost_days a JOIN usage_cost_coverage ready ON ready.device=a.device
          LEFT JOIN losses l ON l.device=a.device AND l.tool=a.tool AND l.source_day=a.day
             AND a.account NOT GLOB 'gx-*';
        """

    static func index(_ value: SyncJSON, binding: [SyncDatabase.Value], db: SyncDatabase) throws {
        guard validate(value) != nil, let tool = value["tool"]?.text, let day = value["day"]?.text,
              let tokens = value["tokens"]?.number, let cost = value["micros"]?.number else { return }
        let rows = value["models"]?.items ?? []
        let models = try SyncJSON.array(rows.prefix(20).compactMap { row in
            guard let fields = row.items, fields.count == 3, let name = fields[0].text, SyncUsage.validModel(name),
                  let count = fields[1].number, (0...tokens).contains(count),
                  let micros = fields[2].number, (0...cost).contains(micros) else { return nil }
            return row
        }).encoded()
        try db.run("INSERT INTO usage_cost_days VALUES (?,?,?,?,?,?,?,?,?)", binding
            + [.text(tool), .text(day), .int(value["early"]?.boolean == true ? 1 : 0), .int(tokens), .int(cost), .bytes(models), .text(value["account"]?.text ?? "")])
    }

    /// Device IDs are already validated roster UUIDs. Cursor's billing feed
    /// includes both Cursor and Grok Bot. Pick a complete day observation by
    /// cost, then tokens, since the archive has no portable account key.
    static func table(_ ids: Set<String>, excludingEarly: Set<String>, schema: String = "device_usage.",
                      combineAccounts: Bool = true, ledger: Bool = false) -> String {
        func list(_ values: Set<String>) -> String {
            values.sorted().map { "'\($0)'" }.joined(separator: ",")
        }
        let selected = """
            SELECT * FROM \(schema)usage_cost_adjusted
             WHERE device IN (\(list(ids))) AND (early=0 OR device NOT IN (\(list(excludingEarly))))
            """
        // A single device still needs local/dashboard reconciliation.
        let native = ledger ? "ledger_days" : (combineAccounts ? "baseline" : "selected")
        let tokenSource = ledger ? """
            ledger_days AS (
                SELECT device,tool,day,early,NULL AS models,'' AS account,NULL AS model_losses,tokens,0 AS micros
                  FROM \(schema)usage_token_adjusted
                 WHERE device IN (\(list(ids))) AND (early=0 OR device NOT IN (\(list(excludingEarly))))
            ),
            """ : ""
        return """
            (WITH observed AS (\(selected)), selected AS (
                SELECT * FROM observed WHERE account NOT GLOB 'gx-*'
             ), anonymous AS (
                SELECT device,day,tokens,micros FROM selected
                 WHERE tool='cursor' AND account='' AND tokens>0
             ), doubled AS (
                -- Old desktop + browser imports could duplicate the entire
                -- same-account stream. Require matching date sets, varied
                -- usage, and exact duplication of BOTH series throughout.
                SELECT a.device FROM anonymous a JOIN anonymous b ON a.day=b.day AND a.device<>b.device
                 GROUP BY a.device,b.device
                HAVING COUNT(*)>=7 AND COUNT(DISTINCT b.tokens)>=3 AND MIN(b.micros)>0
                   AND COUNT(*)=(SELECT COUNT(*) FROM anonymous x WHERE x.device=a.device)
                   AND COUNT(*)=(SELECT COUNT(*) FROM anonymous x WHERE x.device=b.device)
                   AND MIN(a.tokens=2*b.tokens AND ABS(a.micros-2*b.micros)<=2)=1
             ), ranked AS (
                SELECT *,ROW_NUMBER() OVER (PARTITION BY day,account ORDER BY micros DESC,tokens DESC,device) AS copy
                  FROM selected WHERE tool='cursor' AND (account!='' OR device NOT IN (SELECT device FROM doubled))
             ), named AS (
                SELECT day,SUM(micros) AS micros,SUM(tokens) AS tokens
                  FROM ranked WHERE copy=1 AND account!='' GROUP BY day
             )
             , baseline AS (
             SELECT * FROM selected WHERE tool!='cursor'
             UNION ALL
             SELECT r.device,r.tool,r.day,r.early,r.models,r.account,r.model_losses,r.tokens,r.micros
               FROM ranked r LEFT JOIN named n ON n.day=r.day
              WHERE r.copy=1 AND (
                 (r.account='' AND (n.micros IS NULL OR (r.micros,r.tokens)>(n.micros,n.tokens)))
                 OR (r.account!='' AND NOT EXISTS (
                     SELECT 1 FROM ranked unknown WHERE unknown.day=r.day AND unknown.account='' AND unknown.copy=1
                        AND (unknown.micros,unknown.tokens)>(n.micros,n.tokens)
                 ))
              )), cloud AS (
                SELECT *,ROW_NUMBER() OVER (PARTITION BY day,tool,account ORDER BY tokens DESC,device) AS choice
                  FROM observed WHERE account GLOB 'gx-*'
             ), \(tokenSource) native_days AS (
                SELECT device,day,tool,SUM(tokens) AS total FROM \(native)
                 WHERE tool IN (SELECT DISTINCT tool FROM cloud) GROUP BY device,day,tool
             ), shifted AS (
                -- Keep the displayed local day. Only the overlap calculation
                -- moves known cross-midnight requests to their UTC chart day.
                SELECT d.device,d.tool,d.day,date(e.ts,'unixepoch') AS utc,
                       SUM(e.fresh_input+e.output+e.cache_read+e.cache_creation) AS amount
                  FROM native_days d JOIN \(schema)usage_remote_events e
                    ON e.device=d.device AND e.tool=d.tool AND e.source_day=d.day
                 WHERE d.tool='grok' AND e.winner=1 AND e.via IS NULL AND COALESCE(e.status,'')!='failed'
                   AND date(e.ts,'unixepoch')<>d.day
                 GROUP BY d.device,d.tool,d.day,utc
                 UNION ALL
                 SELECT device,'cursor',day,date(day,'-1 day'),previous_utc
                   FROM \(schema)usage_cursor_utc WHERE previous_utc>0
                 UNION ALL
                 SELECT device,'cursor',day,date(day,'+1 day'),next_utc
                   FROM \(schema)usage_cursor_utc WHERE next_utc>0
             ), transfers AS (
                SELECT s.*,MIN(MAX(0,d.total-COALESCE(SUM(s.amount) OVER (
                    PARTITION BY s.device,s.tool,s.day ORDER BY s.utc
                    ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),0)),s.amount) AS moved FROM shifted s
                  JOIN native_days d USING(device,tool,day)
             ), covered AS (
                SELECT day,tool,SUM(n) AS counted FROM (
                    SELECT day,tool,total AS n FROM native_days
                    UNION ALL SELECT day,tool,-moved FROM transfers
                    UNION ALL SELECT utc,tool,moved FROM transfers
                ) GROUP BY day,tool
             ), remainder AS (
                SELECT c.*,MAX(0, c.tokens - MAX(0,COALESCE(b.counted,0) -
                    COALESCE(SUM(c.tokens) OVER (PARTITION BY c.day,c.tool
                       ORDER BY (c.account GLOB '*-Grok-Build') DESC,(c.account GLOB '*-Cursor') DESC,c.account
                       ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),0))) AS extra
                FROM cloud c LEFT JOIN covered b ON c.day=b.day AND c.tool=b.tool WHERE c.choice=1
             )
             SELECT * FROM \(native)
             UNION ALL
             SELECT device,tool,day,early,models,account,NULL,extra,0 FROM remainder WHERE extra>0)
            """
    }

    static func contribution(_ db: SyncDatabase, scope: SyncUsageAttachment, calendar: Calendar,
                             now: Date) throws -> DeviceSyncCostContribution {
        let published = Set(try db.all("SELECT device FROM usage_cost_coverage").compactMap { $0[0].text })
        let devices = scope.devices.union([scope.localDevice]).intersection(published)
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        func build(_ ids: Set<String>, combined: Bool) throws -> [String: [ToolType: CostSnapshot]] {
            var builders: [String: [ToolType: RemoteCostSnapshotBuilder]] = [:]
            var cursorDays: [String: [String: [DailyCostPoint]]] = [:]
            let source = table(ids, excludingEarly: scope.excludedLegacyDevices, schema: "", combineAccounts: combined)
            try db.rows("SELECT device,tool,day,tokens,micros,models,account,model_losses FROM \(source) ORDER BY device,tool,day", []) { row in
                guard let id = row[0].text, let tool = row[1].text.flatMap(ToolType.init(rawValue:)),
                      let day = row[2].text.flatMap(formatter.date(from:)),
                      let tokens = row[3].int, let micros = row[4].int else { return }
                let key = combined ? "" : id
                if tool == .cursor, let account = row[6].text {
                    cursorDays[key, default: [:]][account, default: []].append(.init(
                        date: day, costUSD: Double(micros) / 1_000_000, totalTokens: Int(tokens)))
                }
                let fallback = RemoteCostSnapshotBuilder(tool: tool, now: now, calendar: calendar)
                var remainingTokens = tokens
                var remainingMicros = micros
                for model in adjustedModels(row[5].bytes, losses: row[7].text, tokens: tokens, micros: micros) {
                    builders[key, default: [:]][tool, default: fallback].add(
                        occurredAt: day, model: model.name, tokens: Int(model.tokens),
                        costUSD: Double(model.micros) / 1_000_000, requestCount: 0, dailyOnly: true)
                    remainingTokens -= model.tokens
                    remainingMicros -= model.micros
                }
                if remainingTokens > 0 || remainingMicros > 0 || builders[key]?[tool] == nil {
                    builders[key, default: [:]][tool, default: fallback].add(
                        occurredAt: day, model: nil, tokens: Int(remainingTokens),
                        costUSD: Double(remainingMicros) / 1_000_000, requestCount: 0, dailyOnly: true)
                }
            }
            return Dictionary(uniqueKeysWithValues: builders.map { key, byTool in
                var snapshots = byTool.mapValues { $0.snapshot(sourceCount: 1) }
                snapshots[.cursor]?.cursorAccountDays = cursorDays[key]
                return (key, snapshots)
            })
        }
        var snapshots = try build(devices, combined: false)
        for id in devices where snapshots[id] == nil { snapshots[id] = [:] }
        let included = devices.subtracting(scope.excludedDevices)
        let combined = try build(included, combined: true)
        let tokenDays = try SyncTokenAuthority.days(db, devices: included, excludingEarly: scope.excludedLegacyDevices,
                                                     formatter: formatter)
        return .init(snapshots: snapshots, replacements: [:], publishedTotal: combined[""] ?? [:],
                     publishedTokenDays: tokenDays)
    }

    struct ModelDay {
        let name: String
        let tokens: Int64
        let micros: Int64
    }

    static func adjustedModels(_ bytes: Data?, losses: String?, tokens: Int64, micros: Int64) -> [ModelDay] {
        guard let bytes, let rows = (try? SyncJSON.parse(bytes))?.items else { return [] }
        let deductions = losses.flatMap { try? SyncJSON.parse(Data($0.utf8)) }
        var remainingTokens = tokens
        var remainingMicros = micros
        return rows.compactMap { row in
            guard let fields = row.items, fields.count == 3, let name = fields[0].text,
                  let tokens = fields[1].number, let cost = fields[2].number else { return nil }
            let lost = deductions?[name]?.items
            let count = min(remainingTokens, max(0, tokens - (lost?.first?.number ?? 0)))
            let amount = min(remainingMicros, max(0, cost - (lost?.last?.number ?? 0)))
            remainingTokens -= count
            remainingMicros -= amount
            return ModelDay(name: name, tokens: count, micros: amount)
        }
    }

    static func combine(tool: ToolType, snapshots: [CostSnapshot], now: Date) -> CostSnapshot {
        guard tool == .cursor, snapshots.count > 1 else {
            return CostSnapshotAggregator.combinedSnapshot(tool: tool, snapshots: snapshots, now: now)
        }
        let calendar = Calendar.current
        let sources = snapshots.flatMap { $0.cursorAccountDays?.map { ($0.key, $0.value) } ?? [("", $0.dailyHistory)] }
        var days: [Date: [String: DailyCostPoint]] = [:]
        for (account, points) in sources {
            for point in points {
                let day = calendar.startOfDay(for: point.date)
                if let previous = days[day]?[account],
                   (previous.costUSD, previous.totalTokens) >= (point.costUSD, point.totalTokens) { continue }
                days[day, default: [:]][account] = point
            }
        }
        var builder = RemoteCostSnapshotBuilder(tool: tool, now: now, calendar: calendar)
        for (day, points) in days.sorted(by: { $0.key < $1.key }) {
            // These rows are already net of known usage. Resolve native
            // account copies first, then add each dashboard remainder once.
            let named = points.keys.sorted().filter { !$0.isEmpty && !$0.hasPrefix("gx-") }.compactMap { points[$0] }
            let remainder = points.filter { $0.key.hasPrefix("gx-") }.values.reduce(0) { $0 + $1.totalTokens }
            let cost = named.reduce(0) { $0 + $1.costUSD }
            let tokens = named.reduce(0) { $0 + $1.totalTokens }
            let unknown = points[""]
            let point = unknown.flatMap { ($0.costUSD, $0.totalTokens) > (cost, tokens) ? $0 : nil }
            builder.add(occurredAt: day, model: nil, tokens: (point?.totalTokens ?? tokens) + remainder,
                        costUSD: point?.costUSD ?? cost, requestCount: 0, dailyOnly: true)
        }
        return builder.snapshot(sourceCount: 1)
    }
}
