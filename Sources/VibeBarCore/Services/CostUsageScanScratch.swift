import Foundation
import SQLite3
import VibeBarLocalKit

/// Exact cross-file deduplication can outlive a source's event batch. Keep
/// that scan-local state in an anonymous SQLite database with a bounded pager.
final class CostUsageScanScratch {
    @TaskLocal static var openDatabase: @Sendable () -> TimelineSQLite? = {
        TimelineSQLite(path: "")
    }

    private let db: TimelineSQLite
    private let insert: OpaquePointer
    private let insertUnkeyed: OpaquePointer?

    init?(claude: Bool) {
        guard let db = Self.openDatabase() else { return nil }
        let success = db.exec("""
            PRAGMA journal_mode=OFF;
            PRAGMA synchronous=OFF;
            PRAGMA temp_store=FILE;
            PRAGMA cache_size=-2048;
            PRAGMA mmap_size=0;
            """)
        let schema = claude ? """
            CREATE TABLE winners (
                key BLOB PRIMARY KEY, priority INTEGER, source TEXT, date REAL, model TEXT,
                input INTEGER, output INTEGER, cache INTEGER, cost REAL, failed INTEGER
            ) WITHOUT ROWID;
            CREATE TABLE unkeyed (date REAL, model TEXT, input INTEGER, output INTEGER, cache INTEGER, cost REAL, failed INTEGER);
            """ : """
            CREATE TABLE seen (harness TEXT, identity BLOB, PRIMARY KEY (harness, identity)) WITHOUT ROWID;
            """
        let sql = claude ? """
            INSERT INTO winners VALUES (?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT (key) DO UPDATE SET
                priority=excluded.priority, source=excluded.source, date=excluded.date, model=excluded.model,
                input=excluded.input, output=excluded.output, cache=excluded.cache,
                cost=excluded.cost, failed=excluded.failed
            WHERE (excluded.priority, excluded.source) < (winners.priority, winners.source)
            """ : "INSERT OR IGNORE INTO seen VALUES (?,?)"
        guard success, db.exec(schema), db.exec("BEGIN"), let insert = db.prepare(sql) else {
            db.close()
            return nil
        }
        self.db = db
        self.insert = insert
        self.insertUnkeyed = claude ? db.prepare("INSERT INTO unkeyed VALUES (?,?,?,?,?,?,?)") : nil
    }

    deinit {
        sqlite3_finalize(insert)
        sqlite3_finalize(insertUnkeyed)
        db.close()
    }

    func record(harness: Harness, identity: UsageNativeIdentity) -> Bool? {
        defer { sqlite3_reset(insert) }
        db.bindText(insert, 1, harness.rawValue)
        // A length prefix preserves tuple boundaries, including embedded NULs.
        var key = Data()
        for field in [identity.kind] + identity.ids {
            let normalized = field.precomposedStringWithCanonicalMapping.utf8
            var length = UInt64(normalized.count).bigEndian
            withUnsafeBytes(of: &length) { key.append(contentsOf: $0) }
            key.append(contentsOf: normalized)
        }
        guard db.bindBlob(insert, 2, key), sqlite3_step(insert) == SQLITE_DONE else { return nil }
        return sqlite3_changes(db.handle) == 1
    }

    func record(_ event: CostUsageScanCache.ParsedEvent, cost: Double) -> Bool {
        let stmt: OpaquePointer
        let first: Int32
        if let message = event.messageId, let request = event.requestId {
            stmt = insert
            let key = "\(message)\u{0}\(request)".precomposedStringWithCanonicalMapping
            guard db.bindBlob(stmt, 1, Data(key.utf8)) else { return false }
            let priority = (event.isSidechain == true ? 2 : 0) + (event.pathRole == .subagent ? 1 : 0)
            sqlite3_bind_int(stmt, 2, Int32(priority))
            db.bindText(stmt, 3, event.sourceKey ?? "")
            first = 4
        } else {
            guard let insertUnkeyed else { return false }
            stmt = insertUnkeyed
            first = 1
        }
        defer { sqlite3_reset(stmt) }
        db.bindDouble(stmt, first, event.date.timeIntervalSinceReferenceDate)
        guard db.bindBlob(stmt, first + 1, Data(event.model.utf8)) else { return false }
        sqlite3_bind_int64(stmt, first + 2, Int64(event.input))
        sqlite3_bind_int64(stmt, first + 3, Int64(event.output))
        sqlite3_bind_int64(stmt, first + 4, Int64(event.cache))
        db.bindDouble(stmt, first + 5, cost)
        sqlite3_bind_int(stmt, first + 6, event.requestStatus == .failed ? 1 : 0)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    func aggregate(into aggregator: inout CostUsageScanner.CostAggregator) -> Bool {
        // Match the previous pass's accumulation order, including its floating
        // point sum: sorted API keys first, then unkeyed events in input order.
        for (table, order) in [("winners", "key"), ("unkeyed", "rowid")] {
            guard let stmt = db.prepare("""
                SELECT date, model, input, output, cache, cost
                FROM \(table) WHERE failed = 0 ORDER BY \(order)
                """) else { return false }
            defer { sqlite3_finalize(stmt) }
            while true {
                let step = sqlite3_step(stmt)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { return false }
                let count = Int(sqlite3_column_bytes(stmt, 1))
                let bytes = sqlite3_column_blob(stmt, 1)?.assumingMemoryBound(to: UInt8.self)
                let model = String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
                aggregator.add(
                    at: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 0)),
                    model: model, input: Int(sqlite3_column_int64(stmt, 2)),
                    output: Int(sqlite3_column_int64(stmt, 3)), cache: Int(sqlite3_column_int64(stmt, 4)),
                    costUSD: sqlite3_column_double(stmt, 5)
                )
            }
        }
        return true
    }
}
