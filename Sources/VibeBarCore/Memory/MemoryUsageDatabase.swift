import Foundation
import SQLite3

enum MemoryQueryTool: String, Sendable {
    case search = "memory.search"
    case context = "memory.context"
}

enum MemoryQueryGrade: String, Sendable {
    case zero, weak, ok
}

struct MemoryQueryEvent: Sendable {
    let date: Date
    let tool: MemoryQueryTool
    let query: String
    let scope: String?
    let domain: String?
    let grade: MemoryQueryGrade
    let ids: [String]
    let client: String
}

struct MemoryQueryMiss {
    let id: Int64
    let query: String
    let zero: Int
    let weak: Int
}

/// The hits and query log share one WAL connection. All access is confined
/// to the queue (apart from construction and destruction). Retrieval enqueues
/// writes without waiting for SQLite; review reads behind already queued writes.
final class MemoryUsageDatabase: @unchecked Sendable {
    private let db: TimelineSQLite
    private let queue = DispatchQueue(label: "VibeBar.MemoryUsage", qos: .utility)
    private static let queryMaxAge: TimeInterval = 30 * 86_400
    private static let queryMaxRows: Int64 = 5_000

    init?(url: URL, now: Date) {
        guard let opened = TimelineSQLite(url: url) else { return nil }
        db = opened
        db.exec("PRAGMA journal_mode = WAL")
        guard db.exec("""
            CREATE TABLE IF NOT EXISTS hits (
                note TEXT NOT NULL,
                device TEXT NOT NULL,
                count INTEGER NOT NULL,
                last_hit REAL NOT NULL,
                PRIMARY KEY (note, device)
            );
            """) else {
            db.close()
            return nil
        }
        queue.async {
            self.db.exec("""
                CREATE TABLE IF NOT EXISTS query_log (
                    id INTEGER PRIMARY KEY,
                    queried_at REAL NOT NULL,
                    tool TEXT NOT NULL,
                    query TEXT,
                    scope TEXT,
                    domain TEXT NOT NULL,
                    grade TEXT NOT NULL,
                    hit_ids TEXT NOT NULL,
                    client TEXT
                );
                CREATE INDEX IF NOT EXISTS query_log_time ON query_log(queried_at);
                CREATE INDEX IF NOT EXISTS query_log_domain_time ON query_log(domain, queried_at);
                """)
            self.pruneQueries(at: now)
        }
    }

    deinit { db.close() }

    func record(notes: [String], device: String, at date: Date) {
        guard !notes.isEmpty else { return }
        queue.async {
            guard let statement = self.db.prepare("""
                INSERT INTO hits (note, device, count, last_hit) VALUES (?, ?, 1, ?)
                ON CONFLICT(note, device) DO UPDATE SET count = count + 1, last_hit = excluded.last_hit
                """) else { return }
            defer { sqlite3_finalize(statement) }
            guard self.db.exec("BEGIN IMMEDIATE") else { return }
            defer {
                if sqlite3_get_autocommit(self.db.handle) == 0 { self.db.exec("ROLLBACK") }
            }
            for note in Set(notes) {
                sqlite3_reset(statement)
                self.db.bindText(statement, 1, note)
                self.db.bindText(statement, 2, device)
                sqlite3_bind_double(statement, 3, date.timeIntervalSince1970)
                guard sqlite3_step(statement) == SQLITE_DONE else { return }
            }
            self.db.exec("COMMIT")
        }
    }

    func record(_ event: MemoryQueryEvent) {
        queue.async { self.insert(event) }
    }

    private func insert(_ event: MemoryQueryEvent) {
        // Scan the full input before clipping it. A detected secret flips
        // only the query field to NULL; the event still contributes telemetry.
        func loggedText(_ input: String?) -> String? {
            guard let trimmed = input?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
                  MemorySecretScanner.finding(in: [trimmed]) == nil else { return nil }
            return String(trimmed.prefix(200))
        }
        let query = loggedText(event.query)
        let client = MemorySecretScanner.finding(in: [event.client]) == nil ? String(event.client.prefix(80)) : nil
        let scope = loggedText(event.scope)
        guard let statement = db.prepare("""
            INSERT INTO query_log (queried_at, tool, query, scope, domain, grade, hit_ids, client)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """) else { return }
        defer { sqlite3_finalize(statement) }
        let ids = (try? JSONEncoder().encode(Array(event.ids.prefix(3)))) ?? Data("[]".utf8)
        db.bindDouble(statement, 1, event.date.timeIntervalSince1970)
        db.bindText(statement, 2, event.tool.rawValue)
        if let query { db.bindText(statement, 3, query) }
        if let scope { db.bindText(statement, 4, scope) }
        db.bindText(statement, 5, event.domain ?? "")
        db.bindText(statement, 6, event.grade.rawValue)
        db.bindText(statement, 7, String(decoding: ids, as: UTF8.self))
        if let client { db.bindText(statement, 8, client) }
        guard db.exec("BEGIN IMMEDIATE") else { return }
        defer {
            if sqlite3_get_autocommit(db.handle) == 0 { db.exec("ROLLBACK") }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { return }
        let cutoff = sqlite3_last_insert_rowid(db.handle) - Self.queryMaxRows
        guard db.exec("DELETE FROM query_log WHERE id <= \(cutoff)"), pruneQueries(at: event.date)
        else { return }
        db.exec("COMMIT")
    }

    @discardableResult
    private func pruneQueries(at date: Date) -> Bool {
        guard let statement = db.prepare("DELETE FROM query_log WHERE queried_at < ?") else { return false }
        defer { sqlite3_finalize(statement) }
        db.bindDouble(statement, 1, date.timeIntervalSince1970 - Self.queryMaxAge)
        return sqlite3_step(statement) == SQLITE_DONE
    }

    /// A domain must be positively named by the caller; the empty key is
    /// exclusively outside domains, including when the caller excludes one.
    func recentMisses(domain: String?, scope: String?, now: Date, limit: Int) -> [MemoryQueryMiss] {
        queue.sync {
            pruneQueries(at: now)
            let scopeClause = scope == nil ? "" : " AND scope = ?"
            guard let statement = db.prepare("""
                SELECT MAX(id), query, SUM(grade = 'zero'), SUM(grade = 'weak')
                FROM query_log
                WHERE domain = ? AND queried_at >= ? AND grade IN ('zero', 'weak')
                    AND query IS NOT NULL\(scopeClause)
                GROUP BY query
                ORDER BY MAX(queried_at) DESC, MAX(id) DESC
                LIMIT ?
                """) else { return [] }
            defer { sqlite3_finalize(statement) }
            db.bindText(statement, 1, domain ?? "")
            db.bindDouble(statement, 2, now.timeIntervalSince1970 - Self.queryMaxAge)
            if let scope { db.bindText(statement, 3, scope) }
            db.bindOptionalInt(statement, scope == nil ? 3 : 4, limit)
            var misses: [MemoryQueryMiss] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let query = db.columnText(statement, 1) else { continue }
                misses.append(MemoryQueryMiss(
                    id: sqlite3_column_int64(statement, 0), query: query,
                    zero: Int(sqlite3_column_int64(statement, 2)), weak: Int(sqlite3_column_int64(statement, 3))
                ))
            }
            return misses
        }
    }

    /// Summed over every device row present.
    func counts() -> [String: Int] {
        queue.sync {
            guard let statement = db.prepare("SELECT note, SUM(count) FROM hits GROUP BY note") else { return [:] }
            defer { sqlite3_finalize(statement) }
            var result: [String: Int] = [:]
            while sqlite3_step(statement) == SQLITE_ROW {
                if let note = db.columnText(statement, 0) { result[note] = Int(sqlite3_column_int64(statement, 1)) }
            }
            return result
        }
    }
}
