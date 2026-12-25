import Foundation
import SQLite3

/// Actor-confined. A damaged or future database disables persistence for
/// this run. Never recreate a store whose contents we couldn't read.
final class ResetReadingJournal {
    let url: URL
    private var db: TimelineSQLite?
    private(set) var rows: [SubscriptionHistoryKey: [ResetReading]] = [:]
    private var attempted = false
    var isReadable: Bool { db != nil }
    private var lastPrune: Date?

    init(history: URL) {
        let parent = history.deletingLastPathComponent().resolvingSymlinksInPath()
        url = parent.appendingPathComponent(history.deletingPathExtension().lastPathComponent + ".readings.sqlite3")
    }

    deinit { db?.close() }

    func load() {
        guard !attempted else { return }
        attempted = true
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        } catch { return }
        let exists = fm.fileExists(atPath: url.path)
        if !exists {
            let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return }
            close(fd)
        }
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return }
        if exists {
            guard let probe = TimelineSQLite(url: url, readOnly: true) else { return }
            let version = probe.readUserVersion()
            probe.close()
            guard version == 1 else { return }
        }
        guard let store = TimelineSQLite(url: url) else { return }
        defer { if db == nil { store.close() } }
        if !exists {
            guard store.exec("""
                PRAGMA auto_vacuum=INCREMENTAL;
                BEGIN;
                CREATE TABLE readings(t REAL NOT NULL, payload TEXT NOT NULL);
                CREATE INDEX readings_time ON readings(t);
                PRAGMA user_version=1;
                COMMIT;
                """) else { return }
        }
        guard store.readUserVersion() == 1,
              let query = store.prepare("SELECT payload FROM readings ORDER BY t,rowid") else { return }
        defer { sqlite3_finalize(query) }
        var loaded: [SubscriptionHistoryKey: [ResetReading]] = [:]
        let decoder = JSONDecoder()
        while true {
            let rc = sqlite3_step(query)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW, let text = store.columnText(query, 0),
                  let row = try? decoder.decode(ResetReading.self, from: Data(text.utf8)) else { return }
            loaded[row.key, default: []].append(row)
        }
        rows = loaded
        db = store
    }

    func append(_ batch: [ResetReading]) {
        load()
        let fresh = batch.filter { row in
            guard let lane = rows[row.key] else { return true }
            return !lane.contains { $0.id == row.id }
        }
        guard !fresh.isEmpty else { return }
        for row in fresh {
            let late = rows[row.key]?.last.map { $0.at > row.at } ?? false
            rows[row.key, default: []].append(row)
            if late { rows[row.key]?.sort { $0.at < $1.at } }
        }
        guard let db, let insert = db.prepare("INSERT INTO readings VALUES (?,?)") else { return }
        defer { sqlite3_finalize(insert) }
        guard db.exec("BEGIN IMMEDIATE") else { return }
        for row in fresh {
            guard let data = try? JSONEncoder().encode(row) else { db.exec("ROLLBACK"); return }
            sqlite3_reset(insert)
            db.bindDouble(insert, 1, row.at.timeIntervalSinceReferenceDate)
            db.bindText(insert, 2, String(decoding: data, as: UTF8.self))
            guard sqlite3_step(insert) == SQLITE_DONE else { db.exec("ROLLBACK"); return }
        }
        if !db.exec("COMMIT") { db.exec("ROLLBACK") }
    }

    /// Only after a successful history checkpoint. Keep a day of overlap
    /// for .bak recovery and let SQLite reuse free pages between passes.
    func trim(before cutoff: Date, force: Bool = false) {
        if !force, let lastPrune, cutoff.timeIntervalSince(lastPrune) < 3600 { return }
        lastPrune = cutoff
        for key in rows.keys {
            rows[key]?.removeAll { $0.at < cutoff }
            if rows[key]?.isEmpty == true { rows[key] = nil }
        }
        guard let db, let delete = db.prepare("DELETE FROM readings WHERE t < ?") else { return }
        defer { sqlite3_finalize(delete) }
        db.bindDouble(delete, 1, cutoff.timeIntervalSinceReferenceDate)
        if sqlite3_step(delete) == SQLITE_DONE { db.exec("PRAGMA incremental_vacuum(64)") }
    }

    func closeDatabase() {
        db?.close()
        db = nil
        attempted = false
    }

    func erase() {
        db?.close()
        db = nil
        attempted = false
        lastPrune = nil
        rows = [:]
        for suffix in ["", "-journal", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }
}
