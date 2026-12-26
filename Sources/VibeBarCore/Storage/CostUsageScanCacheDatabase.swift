import Darwin
import Foundation
import SQLite3
import VibeBarLocalKit

/// A connection belongs to one scan. SQLite's rollback journal preserves the
/// last committed generation if a checkpoint fails or the process is killed.
final class CostUsageScanCacheDatabase {
    typealias Header = CostUsageScanCache.Header
    typealias Entry = CostUsageScanCache.FileEntry

    enum Migration {
        case absent
        case committed(Header, preservedDamage: Bool)
        case quarantined
        case deferred
    }

    private struct RestartMigration: Error {}

    private struct GeminiCoverage: Decodable {
        let coveredSessions: [String]?
        let geminiCoverageLost: Bool?
    }

    // A single valid legacy entry can exceed SQLite's maximum row length.
    // Keep normal rows inline and segment large payloads under the same transaction.
    private static let eventChunkBytes = 64 * 1024 * 1024
    private static let maximumJoinedEventBytes = 1024 * 1024 * 1024

    private let db: TimelineSQLite
    private let url: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var statements: [String: OpaquePointer] = [:]
    private var writing = false
    private var failed = false
    private(set) var invalidHeader = false
    private(set) var recoveredDamage = false
    private(set) var checkpointFailed = false
    var isUsable: Bool { !failed && !invalidHeader }

    init?(url: URL) {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return nil
        }
        guard let canonical = Self.canonicalURL(url) else { return nil }
        // Set permissions before SQLite can create a journal or write data.
        let fd = Darwin.open(canonical.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if fd >= 0 {
            Darwin.close(fd)
        } else if errno != EEXIST {
            return nil
        }
        guard let (db, recovered) = Self.open(canonical) else { return nil }
        self.db = db
        self.url = canonical
        recoveredDamage = recovered
    }

    private static func canonicalURL(_ url: URL) -> URL? {
        // SQLite's NOFOLLOW rejects a symlink in any component. Resolve the
        // directory (including macOS's /var alias), and protect the file itself.
        guard let resolved = realpath(url.deletingLastPathComponent().path, nil) else { return nil }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent(url.lastPathComponent)
    }

    private static func open(_ url: URL, mayRecover: Bool = true) -> (TimelineSQLite, Bool)? {
        guard let db = TimelineSQLite(url: url, noFollow: true) else { return nil }
        if db.exec("PRAGMA cache_size = -2048"),
           db.exec("PRAGMA mmap_size = 0"),
           db.exec("PRAGMA secure_delete = ON"),
           db.exec("""
               CREATE TABLE IF NOT EXISTS scan_header (
                   id INTEGER PRIMARY KEY CHECK (id = 1), payload BLOB NOT NULL
               );
               CREATE TABLE IF NOT EXISTS scan_checkpoint (
                   id INTEGER PRIMARY KEY CHECK (id = 1), history_evidence_lost INTEGER NOT NULL
               );
               CREATE TABLE IF NOT EXISTS scan_gemini_coverage (
                   id INTEGER PRIMARY KEY CHECK (id = 1), payload BLOB NOT NULL
               );
               CREATE TABLE IF NOT EXISTS scan_entries (
                   key TEXT PRIMARY KEY, mtime REAL NOT NULL, size INTEGER NOT NULL,
                   usage_version INTEGER, rollout_version INTEGER, moved_usage BLOB,
                   events BLOB NOT NULL
               ) WITHOUT ROWID;
               CREATE TABLE IF NOT EXISTS scan_event_chunks (
                   key TEXT NOT NULL REFERENCES scan_entries(key) ON DELETE CASCADE,
                   ordinal INTEGER NOT NULL, payload BLOB NOT NULL,
                   PRIMARY KEY (key, ordinal)
               ) WITHOUT ROWID;
               CREATE TABLE IF NOT EXISTS scan_legacy_entries (
                   key TEXT PRIMARY KEY REFERENCES scan_entries(key) ON DELETE CASCADE
               ) WITHOUT ROWID;
               """),
           db.exec("PRAGMA foreign_keys = ON") {
            return (db, !mayRecover)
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

    /// Read committed recovery flags without creating or repairing a cache.
    static func recoveryWarnings(at url: URL, tool: ToolType) -> Set<CostUsageScanCache.RecoveryWarning> {
        guard let canonical = canonicalURL(url),
              let db = TimelineSQLite(url: canonical, readOnly: true, noFollow: true) else { return [] }
        defer { db.close() }
        // A busy database can be checked again after the next scan.
        sqlite3_busy_timeout(db.handle, 0)
        guard let statement = db.prepare("""
            SELECT checkpoint.history_evidence_lost,
                   CASE WHEN json_valid(CAST(header.payload AS TEXT))
                        THEN json_extract(CAST(header.payload AS TEXT), '$.geminiCoverageLost')
                   END
            FROM scan_checkpoint AS checkpoint
            LEFT JOIN scan_header AS header ON header.id = checkpoint.id
            WHERE checkpoint.id = 1
            """) else { return [] }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return [] }
        var warnings: Set<CostUsageScanCache.RecoveryWarning> = []
        if sqlite3_column_int(statement, 0) != 0 { warnings.insert(.historyEvidenceLost) }
        if tool == .gemini, sqlite3_column_int(statement, 1) == 1 {
            warnings.insert(.geminiCoverageLost)
        }
        return warnings
    }

    func readHeader() -> Header? {
        query("SELECT payload FROM scan_header WHERE id = 1") { statement in
            let header = decode(Header.self, statement, 0)
            if header == nil { invalidHeader = true }
            return header
        }
    }

    /// Repair a readable database with a corrupt header under the write lock.
    /// The quarantined copy retains every row from before the repair.
    func recoverHeader(to expected: Header, quarantiningLegacy legacy: URL) -> Bool {
        guard begin() else { return false }
        defer { rollback() }
        invalidHeader = false
        let header = readHeader()
        guard !failed else { return false }
        // Another connection may have repaired it while we waited.
        guard header == nil else { return true }
        let fm = FileManager.default
        guard !["-wal", "-shm"].contains(where: { fm.fileExists(atPath: url.path + $0) }) else { return false }
        do {
            try LastGoodStateFile(url: url, maxBytes: .max).copyToQuarantine(now: Date())
        } catch {
            return false
        }
        // Capture a leftover generation for cleanup only after the repair
        // commits. The checkpoint prevents import even if cleanup fails.
        let leftover = try? LegacyScanCacheJSON(url: legacy)
        // Write a valid header in the repair transaction. There is no
        // intermediate "unmigrated" state for a competing scan to observe.
        guard db.exec("""
            INSERT OR IGNORE INTO scan_legacy_entries SELECT key FROM scan_entries;
            UPDATE scan_entries SET size = -1;
            """) else { return false }
        var repaired = expected
        repaired.historyEvidenceLost = true
        if expected.geminiCoverageLost == true {
            // Older databases have only the header. Recover an explicit
            // list if a different header field failed to decode.
            let oldCoverage = query("SELECT payload FROM scan_header WHERE id = 1") {
                decode(GeminiCoverage.self, $0, 0)
            }
            repaired.coveredSessions = readGeminiCoverage()
                ?? (oldCoverage?.geminiCoverageLost == true ? nil : oldCoverage?.coveredSessions)
            if repaired.coveredSessions != nil { repaired.geminiCoverageLost = nil }
        }
        invalidHeader = false
        guard commit(repaired) else {
            invalidHeader = true
            return false
        }
        if let leftover {
            _ = quarantineLegacy(legacy, generation: leftover.generation,
                                 using: LastGoodStateFile(url: legacy, maxBytes: .max))
        }
        recoveredDamage = true
        return true
    }

    func readGeminiCoverage() -> [String]? {
        query("SELECT payload FROM scan_gemini_coverage WHERE id = 1") { decode([String].self, $0, 0) }
    }

    func hasCommittedCheckpoint() -> Bool {
        query("SELECT 1 FROM scan_checkpoint WHERE id = 1") { _ in true } == true
            || query("SELECT 1 FROM scan_entries LIMIT 1") { _ in true } == true
    }

    func hasHistoricalLoss() -> Bool {
        query("SELECT history_evidence_lost FROM scan_checkpoint WHERE id = 1") {
            sqlite3_column_int($0, 0) != 0
        } == true
    }

    func keys() -> [String] { keys("SELECT key FROM scan_entries") }

    func discardableKeys() -> [String] {
        keys("SELECT key FROM scan_entries WHERE key NOT IN (SELECT key FROM scan_legacy_entries)")
    }

    func legacyKeys() -> [String] { keys("SELECT key FROM scan_legacy_entries") }

    private func keys(_ sql: String) -> [String] {
        guard let stmt = prepare(sql) else { failed = true; return [] }
        defer { clear(stmt) }
        var keys: [String] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return keys }
            guard step == SQLITE_ROW, let key = db.columnText(stmt, 0) else { failed = true; return [] }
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
                let events = sqlite3_column_bytes(statement, 5) == 0
                    ? readEventChunks(key)
                    : decode([CostUsageScanCache.ParsedEvent].self, statement, 5)
                guard let events else {
                    recoveredDamage = true
                    return nil
                }
                return Entry(
                    mtime: mtime, size: size, events: events,
                    usageParserVersion: db.columnOptionalInt(statement, 2),
                    rolloutVersion: db.columnOptionalInt(statement, 3),
                    movedUsage: decode(StepDateReceipt.self, statement, 4)
                )
            }
        }
    }

    func setEntry(_ entry: Entry?, key: String, legacy: Bool = false) {
        autoreleasepool {
            guard let entry else {
                mutate("DELETE FROM scan_entries WHERE key = ?") { db.bindText($0, 1, key) }
                return
            }
            do {
                let events = try encoder.encode(entry.events)
                guard events.count <= Self.maximumJoinedEventBytes else { failed = true; return }
                let receipt = try entry.movedUsage.map { try encoder.encode($0) }
                let chunked = events.count > Self.eventChunkBytes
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
                    bind(chunked ? Data() : events, stmt, 7)
                }
                if chunked { writeEventChunks(events, key: key) }
                if legacy {
                    mutate("INSERT OR IGNORE INTO scan_legacy_entries VALUES (?)") { db.bindText($0, 1, key) }
                }
            } catch {
                failed = true
            }
        }
    }

    private func writeEventChunks(_ events: Data, key: String) {
        for start in stride(from: 0, to: events.count, by: Self.eventChunkBytes) {
            guard !failed else { return }
            let end = min(start + Self.eventChunkBytes, events.count)
            let payload = events.subdata(in: start..<end)
            mutate("INSERT INTO scan_event_chunks VALUES (?, ?, ?)") { statement in
                db.bindText(statement, 1, key)
                sqlite3_bind_int64(statement, 2, Int64(start / Self.eventChunkBytes))
                bind(payload, statement, 3)
            }
        }
    }

    private func readEventChunks(_ key: String) -> [CostUsageScanCache.ParsedEvent]? {
        guard let statement = prepare("""
            SELECT ordinal, payload FROM scan_event_chunks WHERE key = ? ORDER BY ordinal
            """) else { return nil }
        defer { clear(statement) }
        db.bindText(statement, 1, key)
        var events = Data()
        var ordinal: Int64 = 0
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, sqlite3_column_int64(statement, 0) == ordinal,
                  let bytes = sqlite3_column_blob(statement, 1)?.assumingMemoryBound(to: UInt8.self)
            else { return nil }
            let size = Int(sqlite3_column_bytes(statement, 1))
            guard size <= Self.eventChunkBytes, events.count <= Self.maximumJoinedEventBytes - size else { return nil }
            events.append(bytes, count: size)
            ordinal += 1
        }
        return try? decoder.decode([CostUsageScanCache.ParsedEvent].self, from: events)
    }

    func setMovedUsage(_ receipt: StepDateReceipt, key: String) {
        guard let data = try? encoder.encode(receipt) else { failed = true; return }
        mutate("UPDATE scan_entries SET moved_usage = ? WHERE key = ?") { stmt in
            bind(data, stmt, 1)
            db.bindText(stmt, 2, key)
        }
    }

    func reset(to header: Header, cutoff: Date?) {
        // Invalidate the fingerprints while keeping evidence of each source
        // until discovery can prove it is still available or retention expires.
        mutate("INSERT OR IGNORE INTO scan_legacy_entries SELECT key FROM scan_entries")
        invalidateLegacyFingerprints()
        if let cutoff { expireLegacyEntries(legacyKeys(), before: cutoff) }
        commit(header)
    }

    @discardableResult
    func expireLegacyEntries(_ keys: [String], before cutoff: Date?) -> Bool {
        var changed = false
        for key in keys {
            guard let old = entry(key) else { continue }
            let events = cutoff.map { cutoff in old.events.filter { $0.date >= cutoff } } ?? old.events
            guard events.isEmpty || events.count != old.events.count else { continue }
            changed = true
            let entry = Entry(mtime: old.mtime, size: old.size, events: events,
                              usageParserVersion: old.usageParserVersion,
                              rolloutVersion: old.rolloutVersion, movedUsage: old.movedUsage)
            setEntry(events.isEmpty ? nil : entry, key: key, legacy: true)
        }
        return changed
    }

    func replace(with entries: [String: Entry], header: Header) {
        mutate("DELETE FROM scan_entries")
        for (key, entry) in entries {
            setEntry(entry, key: key)
        }
        commit(header)
    }

    @discardableResult
    func commit(_ proposed: Header) -> Bool {
        var header = proposed
        // The marker survives a missing header and serializes the sticky
        // evidence across writers that may have loaded an older header.
        if begin(), hasHistoricalLoss() { header.historyEvidenceLost = true }
        mutate("INSERT OR REPLACE INTO scan_checkpoint VALUES (1, ?)") {
            sqlite3_bind_int($0, 1, header.historyEvidenceLost == true ? 1 : 0)
        }
        if let sessions = header.coveredSessions {
            // Keep an independently decodable copy in the same transaction.
            let covered = Set(sessions).union(readGeminiCoverage() ?? []).sorted()
            header.coveredSessions = covered
            if let payload = try? encoder.encode(covered) {
                mutate("INSERT OR REPLACE INTO scan_gemini_coverage VALUES (1, ?)") { bind(payload, $0, 1) }
            } else {
                failed = true
            }
        }
        if let payload = try? encoder.encode(header) {
            mutate("INSERT OR REPLACE INTO scan_header VALUES (1, ?)") { bind(payload, $0, 1) }
        } else {
            failed = true
        }
        let success = writing && !failed && db.exec("COMMIT")
        if !success {
            rollback()
            checkpointFailed = true
            SafeLog.warn("Could not checkpoint the usage scan cache")
        } else {
            writing = false
        }
        return success
    }

    func migrate(from url: URL, expected: Header, cutoff: Date?) -> Migration {
        // Opening the legacy file happens under the writer lock. A second
        // scanner then sees either the old generation or the committed header.
        guard begin() else { return .deferred }
        defer { rollback() }
        if let committed = readHeader() { return .committed(committed, preservedDamage: false) }
        guard isUsable else { return .deferred }
        let quarantine = LastGoodStateFile(url: url, maxBytes: .max)
        var generation: LegacyScanCacheJSON.Generation?
        do {
            let reader = try LegacyScanCacheJSON(url: url)
            generation = reader.generation
            var skippedEntry = false
            var header = try reader.read { key, data in
                try autoreleasepool {
                    try Task.checkCancellation()
                    let decoded: Entry
                    do {
                        decoded = try decoder.decode(Entry.self, from: data)
                    } catch is DecodingError {
                        skippedEntry = true
                        return
                    }
                    let entry: Entry
                    if let cutoff {
                        entry = Entry(mtime: decoded.mtime, size: decoded.size,
                                      events: decoded.events.filter { $0.date >= cutoff },
                                      usageParserVersion: decoded.usageParserVersion,
                                      rolloutVersion: decoded.rolloutVersion, movedUsage: decoded.movedUsage)
                    } else {
                        entry = decoded
                    }
                    let hashed = key.hasPrefix("path-v1-") ? key : CostUsageScanCache.entryKey(for: key)
                    // The hashed entry wins when both spellings are present.
                    if hashed == key || entryMetadata(hashed) == nil {
                        setEntry(entry, key: hashed, legacy: true)
                    }
                    guard !failed else { throw RestartMigration() }
                }
            }
            try Task.checkCancellation()
            guard reader.generation.matches(url) else { return .deferred }
            // A downgrade must leave a newer legacy generation available.
            guard header.schemaVersion <= expected.schemaVersion else { return .deferred }
            if header.schemaVersion != expected.schemaVersion {
                // Older projections can still be kept for rotated sources.
                var replacement = expected
                replacement.coveredSessions = header.coveredSessions
                replacement.geminiCoverageLost = header.geminiCoverageLost
                replacement.historyEvidenceLost = header.historyEvidenceLost
                header = replacement
                invalidateLegacyFingerprints()
            }
            if header.retentionDays != expected.retentionDays {
                let storedDays = header.retentionDays ?? 0
                let requestedDays = expected.retentionDays ?? 0
                if storedDays > 0, requestedDays == 0 || requestedDays > storedDays {
                    invalidateLegacyFingerprints()
                }
                header.retentionDays = expected.retentionDays
            }
            // Preserve even partially damaged generations before departing
            // from the original bytes. A failed copy leaves migration pending.
            if skippedEntry { try quarantine.copyToQuarantine(now: Date()) }
            if skippedEntry || expected.historyEvidenceLost == true {
                header.historyEvidenceLost = true
            }
            if expected.geminiCoverageLost == true {
                if header.coveredSessions != nil, header.geminiCoverageLost != true {
                    // A witness says a cache once existed. The readable legacy
                    // coverage is still evidence for suppressing telemetry.
                    header.geminiCoverageLost = nil
                } else {
                    header.coveredSessions = nil
                    header.geminiCoverageLost = true
                }
            }
            header.importedLegacy = reader.generation
            guard commit(header) else { return .deferred }
            return .committed(header, preservedDamage: skippedEntry)
        } catch is LegacyScanCacheJSON.Missing {
            return .absent
        } catch is LegacyScanCacheJSON.Invalid {
            return quarantineLegacy(url, generation: generation, using: quarantine)
        } catch is DecodingError {
            return quarantineLegacy(url, generation: generation, using: quarantine)
        } catch {
            if !Task.isCancelled { SafeLog.warn("Could not migrate the legacy usage scan cache") }
            return .deferred
        }
    }

    private func invalidateLegacyFingerprints() {
        mutate("UPDATE scan_entries SET size = -1 WHERE key IN (SELECT key FROM scan_legacy_entries)")
    }

    private func quarantineLegacy(
        _ url: URL, generation: LegacyScanCacheJSON.Generation?, using store: LastGoodStateFile
    ) -> Migration {
        guard !Task.isCancelled, generation?.matches(url) == true else { return .deferred }
        let previous = store.quarantinedNames()
        let target = store.quarantineDestination(now: Date(), previous: previous)
        do {
            try FileManager.default.moveItem(at: url, to: target)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            store.trimQuarantine(previous: previous)
            return .quarantined
        } catch {
            return .deferred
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
