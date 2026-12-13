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
        return "\(action) \(id.uuidString)\(replacement) · \(activeCount) active in this session and domain. \(next)"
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

    func prune(at date: Date) throws {
        guard let statement = db.prepare("DELETE FROM correction_sessions WHERE last_activity <= ?")
        else { throw Failure.storage }
        defer { sqlite3_finalize(statement) }
        db.bindDouble(statement, 1, date.timeIntervalSince1970 - Self.lifetime)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Failure.storage }
    }

    /// A failed change leaves the previous row intact. Returning touch
    /// reflects activity only when the caller had entries in its own domain.
    func access<T>(
        _ session: MemoryCorrectionSession, at date: Date,
        _ operation: (inout [Entry]) throws -> (value: T, touch: Bool)
    ) throws -> T {
        // Commit expiry independently: a request for an expired ID still
        // reports an unknown correction without rolling the cleanup back.
        try prune(at: date)
        guard db.exec("BEGIN IMMEDIATE") else { throw Failure.storage }
        defer {
            if sqlite3_get_autocommit(db.handle) == 0 { db.exec("ROLLBACK") }
        }
        var entries = try read(session)
        let result = try operation(&entries)
        if result.touch { try write(entries, session: session, at: date) }
        guard db.exec("COMMIT") else { throw Failure.storage }
        return result.value
    }

    private func read(_ session: MemoryCorrectionSession) throws -> [Entry] {
        guard let statement = db.prepare("SELECT entries FROM correction_sessions WHERE session = ?")
        else { throw Failure.storage }
        defer { sqlite3_finalize(statement) }
        db.bindText(statement, 1, session.key)
        switch sqlite3_step(statement) {
        case SQLITE_DONE: return []
        case SQLITE_ROW:
            guard let json = db.columnText(statement, 0) else { throw Failure.storage }
            return try JSONDecoder().decode([Entry].self, from: Data(json.utf8))
        default: throw Failure.storage
        }
    }

    private func write(_ entries: [Entry], session: MemoryCorrectionSession, at date: Date) throws {
        guard let statement = db.prepare("""
            INSERT INTO correction_sessions (session, last_activity, entries) VALUES (?, ?, ?)
            ON CONFLICT(session) DO UPDATE SET last_activity = excluded.last_activity, entries = excluded.entries
            """)
        else { throw Failure.storage }
        defer { sqlite3_finalize(statement) }
        db.bindText(statement, 1, session.key)
        db.bindDouble(statement, 2, date.timeIntervalSince1970)
        db.bindText(statement, 3, String(decoding: try JSONEncoder().encode(entries), as: UTF8.self))
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Failure.storage }
    }
}
