import Darwin
import Foundation
import SQLite3
import VibeBarLocalKit

/// A connection belongs to one scan. SQLite's rollback journal preserves the
/// last committed generation if a checkpoint fails or the process is killed.
final class CostUsageScanCacheDatabase {
    typealias Header = CostUsageScanCache.Header
    typealias Entry = CostUsageScanCache.FileEntry

    private let db: TimelineSQLite
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var statements: [String: OpaquePointer] = [:]
    private var writing = false
    private var failed = false
    var isUsable: Bool { !failed }

    init?(url: URL) {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return nil
        }
        // SQLite's NOFOLLOW rejects a symlink in any component. Resolve the
        // directory (including macOS's /var alias), and protect the file itself.
        guard let resolved = realpath(directory.path, nil) else { return nil }
        defer { free(resolved) }
        let canonical = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent(url.lastPathComponent)
        // Set permissions before SQLite can create a journal or write data.
        let fd = Darwin.open(canonical.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if fd >= 0 {
            Darwin.close(fd)
        } else if errno != EEXIST {
            return nil
        }
        guard let db = Self.open(canonical) else { return nil }
        self.db = db
    }

    private static func open(_ url: URL, mayRecover: Bool = true) -> TimelineSQLite? {
        guard let db = TimelineSQLite(url: url, noFollow: true) else { return nil }
        if db.exec("PRAGMA cache_size = -2048"),
           db.exec("PRAGMA mmap_size = 0"),
           db.exec("PRAGMA secure_delete = ON"),
           db.exec("""
               CREATE TABLE IF NOT EXISTS scan_header (
                   id INTEGER PRIMARY KEY CHECK (id = 1), payload BLOB NOT NULL
               );
               CREATE TABLE IF NOT EXISTS scan_entries (
                   key TEXT PRIMARY KEY, mtime REAL NOT NULL, size INTEGER NOT NULL,
                   usage_version INTEGER, rollout_version INTEGER, moved_usage BLOB,
                   events BLOB NOT NULL
               ) WITHOUT ROWID;
               """) {
            return db
        }
        let code = sqlite3_errcode(db.handle)
        db.close()
        // A busy, protected or temporarily unreadable cache is unknown.
        // Only rebuild confirmed damage, after preserving the original bytes.
        guard mayRecover, code == SQLITE_CORRUPT || code == SQLITE_NOTADB else { return nil }
        let store = LastGoodStateFile(url: url, maxBytes: .max)
        let fm = FileManager.default
        // Never detach a possibly hot journal from its database.
        guard !["-journal", "-wal", "-shm"].contains(where: { fm.fileExists(atPath: url.path + $0) }) else { return nil }
        do {
            try store.copyToQuarantine(now: Date())
            // Keep the already-private inode for the fresh generation.
            let fd = Darwin.open(url.path, O_WRONLY | O_NOFOLLOW)
            guard fd >= 0 else { return nil }
            let truncated = Darwin.fchmod(fd, 0o600) == 0 && Darwin.ftruncate(fd, 0) == 0
            Darwin.close(fd)
            guard truncated else { return nil }
            return open(url, mayRecover: false)
        } catch {
            return nil
        }
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        db.close()
    }

    func readHeader() -> Header? {
        query("SELECT payload FROM scan_header WHERE id = 1") { statement in
            let header = decode(Header.self, statement, 0)
            if header == nil { failed = true }
            return header
        }
    }

    func keys() -> [String] {
        guard let stmt = prepare("SELECT key FROM scan_entries") else { return [] }
        defer { clear(stmt) }
        var keys: [String] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return keys }
            guard step == SQLITE_ROW, let key = db.columnText(stmt, 0) else { return [] }
            keys.append(key)
        }
    }

    func entryMetadata(_ key: String) -> (usageParserVersion: Int?, movedUsage: StepDateReceipt?)? {
        query("SELECT usage_version, moved_usage FROM scan_entries WHERE key = ?", key: key) { statement in
            (db.columnOptionalInt(statement, 0), decode(StepDateReceipt.self, statement, 1))
        }
    }

    func entry(_ key: String, matching fingerprint: (Date, Int64)? = nil) -> Entry? {
        autoreleasepool {
            query("""
                SELECT mtime, size, usage_version, rollout_version, moved_usage, events
                FROM scan_entries WHERE key = ?
                """, key: key) { statement in
                let mtime = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, 0))
                let size = sqlite3_column_int64(statement, 1)
                if let (expectedTime, expectedSize) = fingerprint,
                   size != expectedSize || abs(mtime.timeIntervalSince(expectedTime)) > 1 {
                    return nil
                }
                guard let events = decode([CostUsageScanCache.ParsedEvent].self, statement, 5) else { return nil }
                return Entry(
                    mtime: mtime, size: size, events: events,
                    usageParserVersion: db.columnOptionalInt(statement, 2),
                    rolloutVersion: db.columnOptionalInt(statement, 3),
                    movedUsage: decode(StepDateReceipt.self, statement, 4)
                )
            }
        }
    }

    func setEntry(_ entry: Entry?, key: String) {
        autoreleasepool {
            guard let entry else {
                mutate("DELETE FROM scan_entries WHERE key = ?") { db.bindText($0, 1, key) }
                return
            }
            do {
                let events = try encoder.encode(entry.events)
                let receipt = try entry.movedUsage.map { try encoder.encode($0) }
                mutate("""
                    INSERT OR REPLACE INTO scan_entries
                        (key, mtime, size, usage_version, rollout_version, moved_usage, events)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """) { stmt in
                    db.bindText(stmt, 1, key)
                    db.bindDouble(stmt, 2, entry.mtime.timeIntervalSinceReferenceDate)
                    sqlite3_bind_int64(stmt, 3, entry.size)
                    db.bindOptionalInt(stmt, 4, entry.usageParserVersion)
                    db.bindOptionalInt(stmt, 5, entry.rolloutVersion)
                    bind(receipt, stmt, 6)
                    bind(events, stmt, 7)
                }
            } catch {
                failed = true
            }
        }
    }

    func setMovedUsage(_ receipt: StepDateReceipt, key: String) {
        guard let data = try? encoder.encode(receipt) else { failed = true; return }
        mutate("UPDATE scan_entries SET moved_usage = ? WHERE key = ?") { stmt in
            bind(data, stmt, 1)
            db.bindText(stmt, 2, key)
        }
    }

    func reset(to header: Header) {
        replace(with: [:], header: header)
    }

    func replace(with entries: [String: Entry], header: Header) {
        mutate("DELETE FROM scan_entries")
        for (key, entry) in entries {
            setEntry(entry, key: key)
        }
        commit(header)
    }

    @discardableResult
    func commit(_ header: Header) -> Bool {
        if let payload = try? encoder.encode(header) {
            mutate("INSERT OR REPLACE INTO scan_header VALUES (1, ?)") { bind(payload, $0, 1) }
        } else {
            failed = true
        }
        let success = writing && !failed && db.exec("COMMIT")
        if !success {
            rollback()
            SafeLog.warn("Could not checkpoint the usage scan cache")
        } else {
            writing = false
        }
        return success
    }

    func migrate(from url: URL, expected: Header) -> Header? {
        guard let reader = try? LegacyScanCacheJSON(url: url), begin() else { return nil }
        do {
            if let committed = readHeader() {
                rollback()
                return committed.schemaVersion == expected.schemaVersion && committed.retentionDays == expected.retentionDays
                    ? committed : nil
            }
            if failed { throw LegacyScanCacheJSON.Invalid() }
            let header = try reader.read { key, data in
                try autoreleasepool {
                    try Task.checkCancellation()
                    let entry = try decoder.decode(Entry.self, from: data)
                    let hashed = key.hasPrefix("path-v1-") ? key : CostUsageScanCache.entryKey(for: key)
                    // The hashed entry wins when both spellings are present.
                    if hashed == key || entryMetadata(hashed) == nil {
                        setEntry(entry, key: hashed)
                    }
                    if failed { throw LegacyScanCacheJSON.Invalid() }
                }
            }
            guard header.schemaVersion == expected.schemaVersion, header.retentionDays == expected.retentionDays,
                  commit(header)
            else { rollback(); return nil }
            // The old generation remains available until SQLite commits.
            try? FileManager.default.removeItem(at: url)
            return header
        } catch {
            rollback()
            if !Task.isCancelled { SafeLog.warn("Could not migrate the legacy usage scan cache") }
            return nil
        }
    }

    private func rollback() {
        if writing { db.exec("ROLLBACK") }
        writing = false
        failed = false
    }

    private func begin() -> Bool {
        if !writing { writing = db.exec("BEGIN IMMEDIATE") }
        return writing
    }

    private func mutate(_ sql: String, bind: (OpaquePointer) -> Void = { _ in }) {
        guard !failed else { return }
        guard begin(), let stmt = prepare(sql) else { failed = true; return }
        defer { clear(stmt) }
        bind(stmt)
        if failed || sqlite3_step(stmt) != SQLITE_DONE {
            failed = true
        }
    }

    private func query<T>(_ sql: String, key: String? = nil, read: (OpaquePointer) -> T?) -> T? {
        guard let stmt = prepare(sql) else { failed = true; return nil }
        defer { clear(stmt) }
        if let key { db.bindText(stmt, 1, key) }
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return read(stmt)
        case SQLITE_DONE: return nil
        default: failed = true; return nil
        }
    }

    private func prepare(_ sql: String) -> OpaquePointer? {
        if let cached = statements[sql] { return cached }
        let statement = db.prepare(sql)
        statements[sql] = statement
        return statement
    }

    private func clear(_ statement: OpaquePointer) {
        sqlite3_reset(statement)
        // A prepared insert must not hold its previous event blob.
        sqlite3_clear_bindings(statement)
    }

    private func bind(_ data: Data?, _ statement: OpaquePointer, _ index: Int32) {
        guard let data else { sqlite3_bind_null(statement, index); return }
        if !db.bindBlob(statement, index, data) { failed = true }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ statement: OpaquePointer, _ index: Int32) -> T? {
        guard let bytes = sqlite3_column_blob(statement, index) else { return nil }
        // sqlite owns this memory until the statement is stepped or finalized.
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes),
                        count: Int(sqlite3_column_bytes(statement, index)), deallocator: .none)
        do {
            return try decoder.decode(type, from: data)
        } catch {
            SafeLog.warn("Could not decode a usage scan cache record")
            return nil
        }
    }
}
