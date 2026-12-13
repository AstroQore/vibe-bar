import CryptoKit
import Foundation
import SQLite3

struct MemoryCorrectionSession: Sendable {
    let key: String

    init?(metadata: MCPJSON?) {
        // Codex's tools/call _meta (core/src/mcp_tool_call.rs). Prefer the
        // thread when the client's bridge or session serves multiple threads.
        for field in ["threadId", "sessionId", MCPToolNameTagger.sessionMetaKey] {
            guard let value = metadata?[field]?.stringValue,
                  !value.isEmpty, value.utf8.count <= 256,
                  value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
            else { continue }
            key = SHA256.hash(data: Data("\(field):\(value)".utf8)).map { String(format: "%02x", $0) }.joined()
            return
        }
        return nil
    }
}

struct MemorySessionCorrection: Codable, Sendable {
    let id: UUID
    let text: String

    var line: String {
        "- " + MemoryFormatting.singleLine(text) + " · id " + id.uuidString
    }
}

struct MemoryCorrectionReceipt: Encodable, Sendable {
    let id: UUID
    let action: String
    let activeCount: Int
    let replaces: UUID?
    let next = "If this is a lasting preference or fact, use memory.save separately."

    var text: String {
        let replacement = replaces.map { " (replaced \($0.uuidString))" } ?? ""
        return "\(action) \(id.uuidString)\(replacement) · \(activeCount) active on this connection and domain. \(next)"
    }
}

/// One bounded row per session keeps updates to its cap, domains and expiry
/// atomic. A primary-key lookup decodes at most 50 entries, and expiry uses
/// its own index. All access is on the owning MemoryEngine actor.
final class MemoryCorrectionStore {
    static let fileName = "corrections.sqlite3"
    static let lifetime: TimeInterval = 7 * 86_400
    static let limit = 50

    struct Entry: Codable {
        let correction: MemorySessionCorrection
        let domain: String?
        var promoted = false
    }

    enum Failure: Error {
        case storage
        case unknownCorrection
    }

    private let db: TimelineSQLite
    // Reads extend the live engine's deadline. The maintenance pass persists
    // only the latest touch for each session, in one transaction.
    private var pendingActivity: [String: Date] = [:]

    init?(url: URL) {
        guard let db = TimelineSQLite(url: url) else { return nil }
        guard db.exec("""
            PRAGMA secure_delete = ON;
            CREATE TABLE IF NOT EXISTS correction_sessions (
                session TEXT PRIMARY KEY NOT NULL,
                last_activity REAL NOT NULL,
                entries TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS correction_sessions_activity ON correction_sessions(last_activity);
            """)
        else {
            db.close()
            return nil
        }
        self.db = db
    }

    deinit { db.close() }

    func maintain(at date: Date) throws {
        if pendingActivity.isEmpty {
            try prune(at: date)
            return
        }
        try transaction {
            guard let statement = db.prepare("""
                UPDATE correction_sessions SET last_activity = MAX(last_activity, ?) WHERE session = ?
                """) else { throw Failure.storage }
            defer { sqlite3_finalize(statement) }
            for (key, activity) in pendingActivity {
                sqlite3_reset(statement)
                db.bindDouble(statement, 1, activity.timeIntervalSince1970)
                db.bindText(statement, 2, key)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw Failure.storage }
            }
            try prune(at: date)
        }
        pendingActivity.removeAll()
    }

    private func prune(at date: Date) throws {
        guard let statement = db.prepare("DELETE FROM correction_sessions WHERE last_activity <= ?")
        else { throw Failure.storage }
        defer { sqlite3_finalize(statement) }
        db.bindDouble(statement, 1, date.timeIntervalSince1970 - Self.lifetime)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Failure.storage }
    }

    func noteActivity(_ session: MemoryCorrectionSession, at date: Date) {
        pendingActivity[session.key] = max(pendingActivity[session.key] ?? date, date)
    }

    func read(_ session: MemoryCorrectionSession, at date: Date) throws -> [Entry] {
        guard let statement = db.prepare("SELECT entries, last_activity FROM correction_sessions WHERE session = ?")
        else { throw Failure.storage }
        defer { sqlite3_finalize(statement) }
        db.bindText(statement, 1, session.key)
        switch sqlite3_step(statement) {
        case SQLITE_DONE: return []
        case SQLITE_ROW:
            let storedActivity = sqlite3_column_double(statement, 1)
            let lastActivity = max(storedActivity, pendingActivity[session.key]?.timeIntervalSince1970 ?? storedActivity)
            guard lastActivity > date.timeIntervalSince1970 - Self.lifetime else { return [] }
            guard let json = db.columnText(statement, 0) else { throw Failure.storage }
            return try JSONDecoder().decode([Entry].self, from: Data(json.utf8))
        default: throw Failure.storage
        }
    }

    func update<T>(
        _ session: MemoryCorrectionSession, at date: Date,
        _ operation: (inout [Entry]) throws -> (value: T, changed: Bool)
    ) throws -> T {
        let result = try transaction {
            var entries = try read(session, at: date)
            let result = try operation(&entries)
            if result.changed {
                if entries.isEmpty {
                    try delete(session)
                } else {
                    try write(entries, session: session, at: max(pendingActivity[session.key] ?? date, date))
                }
            }
            return result
        }
        if result.changed { pendingActivity.removeValue(forKey: session.key) }
        return result.value
    }

    private func transaction<T>(_ operation: () throws -> T) throws -> T {
        guard db.exec("BEGIN IMMEDIATE") else { throw Failure.storage }
        defer {
            if sqlite3_get_autocommit(db.handle) == 0 { db.exec("ROLLBACK") }
        }
        let result = try operation()
        guard db.exec("COMMIT") else { throw Failure.storage }
        return result
    }

    private func delete(_ session: MemoryCorrectionSession) throws {
        guard let statement = db.prepare("DELETE FROM correction_sessions WHERE session = ?")
        else { throw Failure.storage }
        defer { sqlite3_finalize(statement) }
        db.bindText(statement, 1, session.key)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Failure.storage }
    }

    private func write(_ entries: [Entry], session: MemoryCorrectionSession, at date: Date) throws {
        guard let statement = db.prepare("""
            INSERT INTO correction_sessions (session, last_activity, entries) VALUES (?, ?, ?)
            ON CONFLICT(session) DO UPDATE SET
                last_activity = MAX(correction_sessions.last_activity, excluded.last_activity), entries = excluded.entries
            """)
        else { throw Failure.storage }
        defer { sqlite3_finalize(statement) }
        db.bindText(statement, 1, session.key)
        db.bindDouble(statement, 2, date.timeIntervalSince1970)
        db.bindText(statement, 3, String(decoding: try JSONEncoder().encode(entries), as: UTF8.self))
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Failure.storage }
    }
}
