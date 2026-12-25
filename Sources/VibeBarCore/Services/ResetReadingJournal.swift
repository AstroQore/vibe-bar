import Foundation
import SQLite3

/// Actor-confined rebuildable evidence. JSON remains authoritative when
/// this file is missing, damaged or owned by a newer version.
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
        if openJournal() == .damaged,
           LastGoodStateFile.quarantineSQLite(url, reason: "invalid reset readings") {
            _ = openJournal()
        }
    }

    private enum Outcome { case ready, unavailable, damaged }

    private func openJournal() -> Outcome {
        if !FileManager.default.fileExists(atPath: url.path) {
            let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return .unavailable }
            close(fd)
        }
        // A hot rollback journal needs a writable connection for recovery.
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let store = TimelineSQLite(url: url) else { return .unavailable }
        defer { if db == nil { store.close() } }
        func failure() -> Outcome {
            switch sqlite3_errcode(store.handle) {
            case SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_ERROR: .damaged
            default: .unavailable
            }
        }
        guard let version = store.readUserVersion() else { return failure() }
        guard version <= 1 else { return .unavailable }
        if version == 0 {
            guard store.exec("""
                PRAGMA auto_vacuum=INCREMENTAL;
                BEGIN IMMEDIATE;
                CREATE TABLE readings(t REAL NOT NULL, payload TEXT NOT NULL);
                CREATE INDEX readings_time ON readings(t);
                PRAGMA user_version=1;
                COMMIT;
                """) else { return failure() }
        }
        guard let query = store.prepare("SELECT payload FROM readings ORDER BY t,rowid") else { return failure() }
        defer { sqlite3_finalize(query) }
        var loaded: [SubscriptionHistoryKey: [ResetReading]] = [:]
        let decoder = JSONDecoder()
        while true {
            let rc = sqlite3_step(query)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { return failure() }
            guard let text = store.columnText(query, 0),
                  let row = try? decoder.decode(ResetReading.self, from: Data(text.utf8)) else { return .damaged }
            loaded[row.key, default: []].append(row)
        }
        rows = loaded
        db = store
        return .ready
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
        if !commit(fresh) {
            // Keep accepting observations in memory. JSON snapshots from
            // this point must not claim the on-disk tail is complete.
            db?.close()
            db = nil
        }
    }

    private func commit(_ fresh: [ResetReading]) -> Bool {
        guard let db, let insert = db.prepare("INSERT INTO readings VALUES (?,?)") else { return false }
        defer { sqlite3_finalize(insert) }
        guard db.exec("BEGIN IMMEDIATE") else { return false }
        for row in fresh {
            guard let data = try? JSONEncoder().encode(row) else { db.exec("ROLLBACK"); return false }
            sqlite3_reset(insert)
            db.bindDouble(insert, 1, row.at.timeIntervalSinceReferenceDate)
            db.bindText(insert, 2, String(decoding: data, as: UTF8.self))
            guard sqlite3_step(insert) == SQLITE_DONE else { db.exec("ROLLBACK"); return false }
        }
        guard db.exec("COMMIT") else { db.exec("ROLLBACK"); return false }
        return true
    }

    /// Only after a successful history checkpoint. Keep a day of overlap
    /// for .bak recovery and let SQLite reuse free pages between passes.
    func trim(before cutoff: Date, through: [SubscriptionHistoryKey: Date], force: Bool = false) {
        if !force, let lastPrune, cutoff.timeIntervalSince(lastPrune) < 3600 { return }
        func removable(_ row: ResetReading) -> Bool {
            row.at < cutoff && row.at <= (through[row.key] ?? .distantPast)
        }
        if let db {
            guard db.exec("BEGIN IMMEDIATE") else { return }
            defer { if sqlite3_get_autocommit(db.handle) == 0 { db.exec("ROLLBACK") } }
            guard let scan = db.prepare("SELECT rowid,payload FROM readings WHERE t < ?") else { return }
            defer { sqlite3_finalize(scan) }
            db.bindDouble(scan, 1, cutoff.timeIntervalSinceReferenceDate)
            var ids: [Int64] = []
            while true {
                let rc = sqlite3_step(scan)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW, let text = db.columnText(scan, 1),
                      let row = try? JSONDecoder().decode(ResetReading.self, from: Data(text.utf8)) else { return }
                if removable(row) { ids.append(sqlite3_column_int64(scan, 0)) }
            }
            guard let delete = db.prepare("DELETE FROM readings WHERE rowid = ?") else { return }
            defer { sqlite3_finalize(delete) }
            for id in ids {
                sqlite3_reset(delete)
                sqlite3_bind_int64(delete, 1, id)
                guard sqlite3_step(delete) == SQLITE_DONE else { return }
            }
            guard db.exec("COMMIT") else { return }
            if !ids.isEmpty { db.exec("PRAGMA incremental_vacuum(64)") }
        }
        lastPrune = cutoff
        for key in rows.keys {
            rows[key]?.removeAll(where: removable)
            if rows[key]?.isEmpty == true { rows[key] = nil }
        }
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
