import CryptoKit
import SQLite3
import Darwin
import Foundation

/// The only schema crossing the hook boundary. Never serialize the original object.
package struct GrokDesktopTurn: Codable, Sendable {
    package let input_tokens, output_tokens, cache_read_tokens, cache_write_tokens: Int
    package var model, model_id: String?
    package let cursor_version: String

    private static func safeModel(_ value: String?) -> String? {
        guard let value, (1...96).contains(value.utf8.count),
              value.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._:-]*\z"#, options: .regularExpression) != nil
        else { return nil }
        return value
    }

    package var sanitized: Self {
        var copy = self
        copy.model = Self.safeModel(model)
        copy.model_id = Self.safeModel(model_id)
        return copy
    }

    package static func source(_ session: String, _ generation: String) -> String {
        PrivacyPreservingHash.fileComponent(prefix: "grok-desktop-v1", rawValue: session + "\0" + generation)
    }

    package var source: String { Self.source(conversation_id, generation_id) }
    package let conversation_id, generation_id, status, hook_event_name: String
    package let loop_count: Int?

    package var valid: Bool {
        func identifier(_ s: String) -> Bool {
            (1...160).contains(s.utf8.count) && s.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || [45, 46, 95, 58].contains($0)
            }
        }
        return cursor_version == "headless" && ![".", ".."].contains(conversation_id)
            && identifier(conversation_id) && identifier(generation_id)
            && hook_event_name == "stop"
            && status == "completed"
            && [input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, loop_count ?? 0]
                .allSatisfy { (0...1_000_000_000).contains($0) }
    }
}

public enum GrokDesktopHook {
    package static let limit = 1024 * 1024
    package static let file = "grok_desktop.sqlite3"

    package struct Record: Codable, Sendable {
        package let date: Date
        package let turn: GrokDesktopTurn
    }

    package static func run(home: String, input: Int32 = STDIN_FILENO,
                           output: Int32 = STDOUT_FILENO) -> Int32 {
        // A full pipe must not turn even an error reply into a hung hook.
        defer {
            let flags = fcntl(output, F_GETFL)
            if flags >= 0, fcntl(output, F_SETFL, flags | O_NONBLOCK) == 0 {
                _ = Darwin.write(output, "{}\n", 3)
                _ = fcntl(output, F_SETFL, flags)
            }
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + 150_000_000
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while bytes.count <= limit {
            var descriptor = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline, poll(&descriptor, 1, Int32((deadline - now) / 1_000_000)) > 0 else { return 0 }
            let count = Darwin.read(input, &buffer, buffer.count)
            if count == 0 { break }
            guard count > 0 else { return 0 }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        guard bytes.count <= limit,
              let turn = try? JSONDecoder().decode(GrokDesktopTurn.self, from: bytes), turn.valid else { return 0 }
        append(turn, home: home)
        return 0
    }

    private struct Consent: Decodable {
        let grokDesktopHookEnabled: Bool
        let grokDesktopHookDrainPending: Bool?
        struct Cost: Decodable { let privacyModeEnabled: Bool }
        let costData: Cost
    }

    static func allowed(_ directory: Int32, requireEnabled: Bool = true, collecting: Bool = false) -> Bool {
        let data = readFile(directory, "settings.json", maximum: 8 * limit)
        guard let settings = try? JSONDecoder().decode(Consent.self, from: data) else { return false }
        return (!collecting || settings.grokDesktopHookDrainPending != true)
            && (!requireEnabled || settings.grokDesktopHookEnabled) && !settings.costData.privacyModeEnabled
    }

    static func settingsPrivacy(_ directory: Int32) -> Bool? {
        struct Privacy: Decodable {
            struct Cost: Decodable { let privacyModeEnabled: Bool? }
            let costData: Cost?
        }
        let data = readFile(directory, "settings.json", maximum: 8 * limit)
        guard let settings = try? JSONDecoder().decode(Privacy.self, from: data) else { return nil }
        return settings.costData?.privacyModeEnabled ?? false
    }

    // A failed settings flush must not let an active producer race the final page.
    package static func drainPending(home: String) -> Bool {
        let fd = directory(home)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let consent = openConsent(fd, home: home)
        guard consent >= 0 else { return false }
        defer { close(consent) }
        return drainPending(fd)
    }

    private static func drainPending(_ fd: Int32) -> Bool {
        let data = readFile(fd, "settings.json", maximum: 8 * limit)
        guard let settings = try? JSONDecoder().decode(Consent.self, from: data) else { return false }
        return settings.grokDesktopHookDrainPending == true && settings.grokDesktopHookEnabled
            && !settings.costData.privacyModeEnabled
    }

    static func readFile(_ directory: Int32, _ name: String, maximum: Int = limit) -> Data {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return Data() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= maximum, info.st_size > 0 else { return Data() }
        var data = Data(count: Int(info.st_size))
        let complete = data.withUnsafeMutableBytes { buffer -> Bool in
            var offset = 0
            while offset < buffer.count {
                let n = Darwin.read(fd, buffer.baseAddress!.advanced(by: offset), min(65536, buffer.count - offset))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
        return complete ? data : Data()
    }

    package static let capacity = 32_768
    package static let retryWindow: TimeInterval = 7 * 86400
    private static let reserves = (0..<64).map { file + ".reserve-\($0)" }
    private static let stagingPrefix = file + ".writing-"
    private static let queuedPrefix = file + ".queued-"
    private static let marker = file + ".truncated"

    static func directory(_ home: String) -> Int32 {
        let base = URL(fileURLWithPath: home).appendingPathComponent(".vibebar")
        if NSClassFromString("XCTestCase") != nil, let pw = getpwuid(getuid()) {
            let actual = URL(fileURLWithPath: String(cString: pw.pointee.pw_dir)).appendingPathComponent(".vibebar")
            guard base.resolvingSymlinksInPath() != actual.resolvingSymlinksInPath() else { return -1 }
        }
        return open(base.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW)
    }

    public static func truncated(home: String) -> Bool {
        let fd = directory(home)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return faccessat(fd, marker, F_OK, 0) == 0
    }

    private static func mark(_ fd: Int32) {
        let flag = openat(fd, marker, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        if flag >= 0 { close(flag) }
    }

    private static func daemon(_ home: String) -> URL {
        URL(fileURLWithPath: home).appendingPathComponent(".grok/agent-host-daemon/sessions")
    }

    private static func verified(_ session: String, home: String) -> Bool {
        var info = stat()
        return lstat(daemon(home).appendingPathComponent(session).path, &info) == 0
            && info.st_mode & S_IFMT == S_IFDIR
    }

    // A headless stop alone cannot prove origin. Until a directory matches,
    // persist neither raw ID. Directory names are lookup material, not secrets.
    private struct Envelope: Codable {
        let source, session, revision: String
        let received: Date
        let loop: Int
        let payload: Data
        let sealed: Bool

        static func digest(_ id: String) -> String {
            PrivacyPreservingHash.fileComponent(prefix: "daemon", rawValue: id)
        }

        static func key(_ id: String) -> SymmetricKey {
            SymmetricKey(data: SHA256.hash(data: Data(("grok-inbox\0" + id).utf8)))
        }

        init(_ turn: GrokDesktopTurn, home: String, date: Date) throws {
            source = turn.source
            session = Self.digest(turn.conversation_id)
            revision = UUID().uuidString
            received = date
            loop = turn.loop_count ?? 0
            let data = try JSONEncoder().encode(turn.sanitized)
            sealed = !verified(turn.conversation_id, home: home)
            if sealed {
                guard let box = try AES.GCM.seal(data, using: Self.key(turn.conversation_id)).combined
                else { throw CocoaError(.fileWriteUnknown) }
                payload = box
            } else {
                payload = data
            }
        }

        func resolve(home: String, names: inout [String: String]?) throws -> GrokDesktopTurn? {
            let data: Data
            if sealed {
                if names == nil {
                    let entries = (try? FileManager.default.contentsOfDirectory(atPath: daemon(home).path)) ?? []
                    names = Dictionary(entries.map { (Self.digest($0), $0) }, uniquingKeysWith: { a, _ in a })
                }
                guard let id = names?[session] else { return nil }
                data = try AES.GCM.open(AES.GCM.SealedBox(combined: payload), using: Self.key(id))
            } else {
                data = payload
            }
            let turn = try JSONDecoder().decode(GrokDesktopTurn.self, from: data)
            guard turn.valid, turn.source == source, !sealed || verified(turn.conversation_id, home: home) else { return nil }
            return turn.sanitized
        }
    }

    // Closing any descriptor for this inode can release another connection's
    // POSIX locks. Serialize through close and leave the inode to SQLite.
    private static let inboxLock = NSLock()
    private static let quarantine = (0..<3).map { file + ".bad-" + String($0) }

    private static func database(_ fd: Int32, create: Bool, recover: Bool = false,
                                 onRecovery: () -> Void = {}) -> TimelineSQLite? {
        var info = stat()
        let exists = fstatat(fd, file, &info, AT_SYMLINK_NOFOLLOW) == 0
        guard exists ? (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1)
                     : (errno == ENOENT && create) else { return nil }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) == 0 else { return nil }
        let url = URL(fileURLWithPath: String(cString: path)).appendingPathComponent(file)
        if let db = TimelineSQLite(url: url, noFollow: true) {
            sqlite3_busy_timeout(db.handle, create && !recover ? 0 : 500)
            guard fstatat(fd, file, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_nlink == 1,
                  info.st_mode & S_IFMT == S_IFREG,
                  fchmodat(fd, file, 0o600, AT_SYMLINK_NOFOLLOW) == 0 else { db.close(); return nil }
            if let version = db.readUserVersion() {
                guard version <= 1 else { db.close(); return nil }
                if db.exec("PRAGMA synchronous=FULL"),
                   version == 1 || db.exec("""
                    BEGIN IMMEDIATE;
                    CREATE TABLE IF NOT EXISTS inbox(
                        source TEXT PRIMARY KEY, first REAL, received REAL, loop INTEGER, revision TEXT, payload TEXT
                    );
                    CREATE INDEX IF NOT EXISTS inbox_revision ON inbox(revision);
                    PRAGMA user_version=1;
                    COMMIT;
                    """),
                   db.exec("SELECT source, first, received, loop, revision, payload FROM inbox LIMIT 0"),
                   !recover || healthy(db) { return db }
            }
            let error = sqlite3_errcode(db.handle)
            db.close()
            guard [SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_CANTOPEN, SQLITE_ERROR, SQLITE_OK].contains(error)
            else { return nil }
        }
        // Only a scanner with exclusive directory access can rotate a broken
        // file. Never rotate on contention, disk pressure or a newer schema.
        guard recover, exists else { return nil }
        for i in (1..<quarantine.count).reversed() {
            _ = renameat(fd, quarantine[i - 1], fd, quarantine[i])
        }
        guard renameat(fd, file, fd, quarantine[0]) == 0 else { return nil }
        unlinkat(fd, file + "-journal", 0)
        onRecovery()
        return database(fd, create: true)
    }

    private static func healthy(_ db: TimelineSQLite) -> Bool {
        guard let check = db.prepare("PRAGMA quick_check(1)") else { return false }
        defer { sqlite3_finalize(check) }
        return sqlite3_step(check) == SQLITE_ROW && db.columnText(check, 0) == "ok"
    }

    private static func queued(_ fd: Int32) -> [String]? {
        let listing = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard listing >= 0 else { return nil }
        guard let stream = fdopendir(listing) else { close(listing); return nil }
        defer { closedir(stream) }
        var files: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else { return errno == 0 ? files : nil }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if [file + ".tmp-", queuedPrefix, stagingPrefix].contains(where: {
                name.hasPrefix($0) && UUID(uuidString: String(name.dropFirst($0.count))) != nil
            }) { files.append(name) }
        }
    }

    // Compact on every write. A duplicate can update a full inbox. The
    // original timestamp survives a delayed reserve import or stale stop.
    private static func store(_ row: Envelope, db: TimelineSQLite, maximum: Int) -> Bool? {
        guard db.exec("BEGIN IMMEDIATE") else { return nil }
        defer { if sqlite3_get_autocommit(db.handle) == 0 { db.exec("ROLLBACK") } }
        guard let data = try? JSONEncoder().encode(row), let statement = db.prepare("""
            INSERT INTO inbox(source, first, received, loop, revision, payload)
            SELECT ?1, ?2, ?2, ?3, ?4, ?5
            WHERE EXISTS(SELECT 1 FROM inbox WHERE source=?1) OR (SELECT count(*) FROM inbox) < ?6
            ON CONFLICT(source) DO UPDATE SET
                first=min(first, excluded.first),
                revision=CASE WHEN (excluded.loop,excluded.received) >= (loop,received)
                              THEN excluded.revision ELSE revision END,
                payload=CASE WHEN (excluded.loop,excluded.received) >= (loop,received)
                             THEN excluded.payload ELSE payload END,
                received=CASE WHEN (excluded.loop,excluded.received) >= (loop,received)
                              THEN excluded.received ELSE received END,
                loop=max(loop, excluded.loop)
            """) else { return nil }
        defer { sqlite3_finalize(statement) }
        db.bindText(statement, 1, row.source)
        db.bindDouble(statement, 2, row.received.timeIntervalSince1970)
        db.bindOptionalInt(statement, 3, row.loop)
        db.bindText(statement, 4, row.revision)
        db.bindText(statement, 5, String(decoding: data, as: UTF8.self))
        db.bindOptionalInt(statement, 6, maximum)
        guard sqlite3_step(statement) == SQLITE_DONE else { return nil }
        let stored = sqlite3_changes(db.handle) != 0
        return db.exec("COMMIT") ? stored : nil
    }

    // A busy inbox takes the same durable spool path whether SQLite or
    // maintenance owns it. A scanner can also recover a dead writer's file.
    private static func reserve(_ row: Envelope, fd: Int32) -> Bool {
        let tmp = stagingPrefix + row.revision
        guard let bytes = try? JSONEncoder().encode(row) else { return false }
        let out = openat(fd, tmp, O_CREAT | O_EXCL | O_EXLOCK | O_NONBLOCK | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { return false }
        defer { close(out); unlinkat(fd, tmp, 0) }
        guard bytes.withUnsafeBytes({ Darwin.write(out, $0.baseAddress!, $0.count) }) == bytes.count,
              fsync(out) == 0 else { return false }
        return renameatx_np(fd, tmp, fd, queuedPrefix + row.revision, UInt32(RENAME_EXCL)) == 0
            && fsync(fd) == 0
    }

    package static func append(_ turn: GrokDesktopTurn, home: String, date: Date = Date(), maximum: Int = capacity) {
        guard turn.valid else { return }
        inboxLock.lock()
        defer { inboxLock.unlock() }
        let fd = directory(home)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let consent = openConsent(fd, home: home)
        guard consent >= 0 else { return }
        defer { close(consent) }
        guard allowed(fd, collecting: true) else { return }
        guard let row = try? Envelope(turn, home: home, date: date) else { mark(fd); return }
        guard lockFile(fd, LOCK_SH | LOCK_NB) else {
            if !reserve(row, fd: fd) { mark(fd) }
            return
        }
        let db = database(fd, create: true)
        defer { db?.close() }
        switch db.flatMap({ store(row, db: $0, maximum: maximum) }) {
        case true: break
        case false: mark(fd)
        case nil: if !reserve(row, fd: fd) { mark(fd) }
        }
    }

    package struct Page: Sendable {
        package var records: [Record] = []
        package var revisions: [String] = []
        package var expired: Set<String> = []
        package var next: Int64 = 0
        package var recovered = false
        package var complete = false
    }

    package static func pending(home: String, after: Int64 = 0, now: Date = Date()) -> Page {
        inboxLock.lock()
        defer { inboxLock.unlock() }
        var page = Page()
        let fd = directory(home)
        guard fd >= 0 else { return page }
        defer { close(fd) }
        let maintenance = after == 0 && lockFile(fd, LOCK_EX | LOCK_NB)
        guard maintenance || lockFile(fd, LOCK_SH) else { return page }
        // Final drain may declare a page complete only after every producer
        // that saw pre-drain settings has finished publishing its envelope.
        let draining = drainPending(fd)
        let consent = openConsent(fd, home: home, exclusive: draining)
        guard consent >= 0 else { return page }
        defer { close(consent) }
        guard allowed(fd, requireEnabled: false), draining == drainPending(fd) else { return page }
        let enabled = allowed(fd)
        var complete = after != 0 || maintenance
        guard let files = maintenance ? outstanding(fd) : [] else { return page }
        guard let db = database(fd, create: !files.isEmpty, recover: maintenance,
                                onRecovery: { page.recovered = true }) else {
            page.complete = complete && files.isEmpty && faccessat(fd, file, F_OK, 0) != 0 && errno == ENOENT
            return page
        }
        defer { db.close() }
        if maintenance {
            for name in files {
                if !importQueued(name, fd: fd, db: db) { complete = false }
            }
            clearMarkerIfEmpty(db, fd: fd)
        }
        guard let query = db.prepare("SELECT rowid,first,payload FROM inbox WHERE rowid>? ORDER BY rowid LIMIT 256")
        else { return page }
        defer { sqlite3_finalize(query) }
        sqlite3_bind_int64(query, 1, after)
        var names: [String: String]?
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            defer { step = sqlite3_step(query) }
            page.next = sqlite3_column_int64(query, 0)
            let first = Date(timeIntervalSince1970: sqlite3_column_double(query, 1))
            guard let text = db.columnText(query, 2),
                  let row = try? JSONDecoder().decode(Envelope.self, from: Data(text.utf8)) else { continue }
            if enabled, let turn = try? row.resolve(home: home, names: &names) {
                page.records.append(Record(date: first, turn: turn))
            } else if now.timeIntervalSince(first) >= retryWindow {
                page.expired.insert(row.revision)
            } else { continue }
            page.revisions.append(row.revision)
        }
        page.complete = complete && step == SQLITE_DONE
        return page
    }

    private static func importQueued(_ name: String, fd: Int32, db: TimelineSQLite) -> Bool {
        // A staged envelope can still belong to a live producer when this
        // scan owns the inbox lock. Opening with O_EXLOCK also handles a
        // writer that was killed before its atomic rename.
        let staged = name.hasPrefix(stagingPrefix)
        let writer = staged ? openat(fd, name, O_RDONLY | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK | O_CLOEXEC) : -1
        if staged && writer < 0 { return false }
        defer { if writer >= 0 { close(writer) } }
        let bytes = readFile(fd, name, maximum: 8192)
        guard let row = try? JSONDecoder().decode(Envelope.self, from: bytes) else {
            if staged || name.hasPrefix(file + ".tmp-") { unlinkat(fd, name, 0) }
            return true
        }
        return store(row, db: db, maximum: capacity) == true && unlinkat(fd, name, 0) == 0
    }

    @discardableResult
    package static func acknowledge(_ page: Page, home: String) -> Int {
        inboxLock.lock()
        defer { inboxLock.unlock() }
        guard !page.revisions.isEmpty else { return 0 }
        let fd = directory(home)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        let maintenance = lockFile(fd, LOCK_EX | LOCK_NB)
        guard maintenance || lockFile(fd, LOCK_SH) else { return 0 }
        let consent = openConsent(fd, home: home)
        guard consent >= 0 else { return 0 }
        defer { close(consent) }
        guard allowed(fd, requireEnabled: false), let db = database(fd, create: false) else { return 0 }
        defer { db.close() }
        let placeholders = page.revisions.map { _ in "?" }.joined(separator: ",")
        guard let query = db.prepare("DELETE FROM inbox WHERE revision IN (\(placeholders)) RETURNING revision") else { return 0 }
        defer { sqlite3_finalize(query) }
        for (i, revision) in page.revisions.enumerated() { db.bindText(query, Int32(i + 1), revision) }
        var count = 0
        while true {
            switch sqlite3_step(query) {
            case SQLITE_ROW:
                if let id = db.columnText(query, 0), page.expired.contains(id) { count += 1 }
            case SQLITE_DONE:
                if maintenance {
                    clearMarkerIfEmpty(db, fd: fd)
                }
                return count
            default: return 0
            }
        }
    }

    private static func outstanding(_ fd: Int32) -> [String]? {
        queued(fd).map { names in
            reserves.filter { faccessat(fd, $0, F_OK, AT_SYMLINK_NOFOLLOW) == 0 } + names
        }
    }

    private static func clearMarkerIfEmpty(_ db: TimelineSQLite, fd: Int32) {
        guard faccessat(fd, marker, F_OK, 0) == 0,
              outstanding(fd)?.isEmpty == true, let query = db.prepare("SELECT 1 FROM inbox LIMIT 1") else { return }
        defer { sqlite3_finalize(query) }
        if sqlite3_step(query) == SQLITE_DONE { unlinkat(fd, marker, 0) }
    }

    @discardableResult
    package static func erase(home: String, onlyWhilePrivate: Bool = false) -> Bool {
        let operation = onlyWhilePrivate ? privacyRecoveryPending(home: home).cleanupOperation : nil
        guard !onlyWhilePrivate || operation != nil else { return false }
        return erase(home: home, privacyOperation: operation)
    }

    @discardableResult
    package static func erase(home: String, privacyOperation: PrivacyCleanup?) -> Bool {
        (try? eraseInbox(home: home, privacyOperation: privacyOperation)) ?? false
    }

    package static func eraseInbox(home: String, privacyOperation: PrivacyCleanup?) throws -> Bool {
        guard privacyOperation == nil || privacyOperation?.home == home else { return false }
        inboxLock.lock()
        defer { inboxLock.unlock() }
        let fd = directory(home)
        guard fd >= 0 else { return privacyOperation == nil && errno == ENOENT }
        defer { close(fd) }
        guard lockFile(fd, LOCK_EX), let queued = queued(fd) else { return false }
        func removeInbox() -> Bool {
            gate.withLock { epochs[home, default: 0] &+= 1 }
            var removed = true
            for name in reserves + quarantine + queued + [file, file + "-journal", file + "-wal", file + "-shm", marker] {
                if privacyOperation == nil && name.hasPrefix(stagingPrefix) {
                    let writer = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
                    if writer < 0 {
                        if errno != ENOENT && errno != EWOULDBLOCK { removed = false }
                        continue
                    }
                    defer { close(writer) }
                    if unlinkat(fd, name, 0) != 0 && errno != ENOENT { removed = false }
                } else if unlinkat(fd, name, 0) != 0 && errno != ENOENT {
                    removed = false
                }
            }
            return fsync(fd) == 0 && removed
        }
        return try withPrivacyCleanup(privacyOperation, removeInbox)
    }
}
