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

    private static func allowed(_ directory: Int32, requireEnabled: Bool = true, collecting: Bool = false) -> Bool {
        guard !hasPrivacyFence(directory), let settings = consent(directory) else { return false }
        return (!collecting || settings.grokDesktopHookDrainPending != true)
            && (!requireEnabled || settings.grokDesktopHookEnabled) && !settings.costData.privacyModeEnabled
    }

    private static func consent(_ directory: Int32) -> Consent? {
        let data = readFile(directory, "settings.json", maximum: 8 * limit)
        return try? JSONDecoder().decode(Consent.self, from: data)
    }

    // A failed settings flush must not let an active producer race the final page.
    package static func drainPending(home: String) -> Bool {
        let fd = directory(home)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard !hasPrivacyFence(fd), let settings = consent(fd) else { return false }
        return settings.grokDesktopHookDrainPending == true && settings.grokDesktopHookEnabled
            && !settings.costData.privacyModeEnabled
    }

    private static func readFile(_ directory: Int32, _ name: String, maximum: Int = limit) -> Data {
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
    private static let marker = file + ".truncated"
    private static let privacyFence = file + ".privacy-discard"

    // Privacy transitions and the ledger's final COMMIT share this gate.
    // The epoch also rejects batches from before a clear followed by re-enable.
    private static let gate = NSLock()
    nonisolated(unsafe) private static var epochs: [String: UInt64] = [:]

    nonisolated(unsafe) private static var privateHomes = Set<String>()
    nonisolated(unsafe) private static var pendingPrivacyDiscards = Set<String>()
    nonisolated(unsafe) private static var privacyFenceLocks: [String: Int32] = [:]
    nonisolated(unsafe) private static var privacyDirectoryLocks: [String: Int32] = [:]

    // Fence in-process commits before publishing consent to the separate
    // receiver. Discard the inbox at the transition, before cost cleanup queues.
    @discardableResult
    public static func privacyChanged(
        home: String, enabled: Bool, persistPrivacySetting: () -> Void = {}
    ) -> Bool {
        if enabled {
            gate.withLock {
                privateHomes.insert(home)
                pendingPrivacyDiscards.insert(home)
                epochs[home, default: 0] &+= 1
            }
        }
        persistPrivacySetting()

        inboxLock.lock()
        defer { inboxLock.unlock() }
        return gate.withLock {
            if !enabled {
                privateHomes.remove(home)
                if let lock = privacyFenceLocks.removeValue(forKey: home) { close(lock) }
            }
            if let locked = privacyDirectoryLocks[home] {
                return enabled ? removeInbox(locked, home: home) : finishDirectoryPrivacyDiscard(home)
            }
            let fd = directory(home)
            guard fd >= 0 else { return errno == ENOENT }
            var keepLock = false
            defer { if !keepLock { close(fd) } }
            guard enabled else { return finishPrivacyDiscard(fd, home: home) }
            if privacyFenceLocks[home] == nil {
                privacyFenceLocks[home] = lockPrivacyFence(fd, mode: LOCK_SH, create: true)
            }
            // Establish the file fence even when a scanner currently owns
            // the directory. It will defer further reads until discard.
            guard lockInbox(fd, mode: LOCK_EX) else { return false }
            if privacyFenceLocks[home] == nil, consent(fd)?.costData.privacyModeEnabled != true {
                // Neither settings nor a file could fence the standalone
                // receiver. Keep the exclusive directory lock through erase.
                privacyDirectoryLocks[home] = fd
                keepLock = true
            }
            return removeInbox(fd, home: home)
        }
    }

    private static func lockInbox(_ fd: Int32, mode: Int32) -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + 50_000_000
        repeat {
            if flock(fd, mode | LOCK_NB) == 0 { return true }
            guard errno == EWOULDBLOCK || errno == EINTR else { return false }
            usleep(1_000)
        } while DispatchTime.now().uptimeNanoseconds < deadline
        return false
    }

    // An owner with no file fence keeps the directory locked until cleanup
    // succeeds. Scanners retry through that same descriptor.
    private static func finishDirectoryPrivacyDiscard(_ home: String) -> Bool {
        guard let locked = privacyDirectoryLocks[home] else { return true }
        guard !privateHomes.contains(home), consent(locked)?.costData.privacyModeEnabled == false,
              removeInbox(locked, home: home) else { return false }
        privacyDirectoryLocks.removeValue(forKey: home)
        pendingPrivacyDiscards.remove(home)
        close(locked)
        return true
    }

    private static func hasPrivacyFence(_ fd: Int32) -> Bool {
        var info = stat()
        return fstatat(fd, privacyFence, &info, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT
    }

    // Privacy owners share the current inode and a discarder must lock it
    // exclusively. If it unlinked the file before we acquired our lock,
    // reject the unlinked generation.
    private static func lockPrivacyFence(_ fd: Int32, mode: Int32, create: Bool = false) -> Int32? {
        let flags = O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        let fence = openat(fd, privacyFence, create ? flags | O_CREAT : flags, 0o600)
        guard fence >= 0 else { return nil }
        var info = stat()
        var current = stat()
        guard fstat(fence, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              flock(fence, mode | LOCK_NB) == 0,
              fstatat(fd, privacyFence, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_dev == info.st_dev, current.st_ino == info.st_ino else {
            close(fence)
            return nil
        }
        return fence
    }

    // Called with both locks held. Regular scans retry a failed discard
    // before reading. The receiver observes the on-disk fence until it clears.
    private static func finishPrivacyDiscard(_ fd: Int32, home: String) -> Bool {
        guard !privateHomes.contains(home) else { return false }
        guard pendingPrivacyDiscards.contains(home) || hasPrivacyFence(fd) else { return true }
        guard consent(fd)?.costData.privacyModeEnabled == false, flock(fd, LOCK_EX | LOCK_NB) == 0
        else { return false }
        defer { flock(fd, LOCK_UN) }
        var fence: Int32?
        defer { if let fence { close(fence) } }
        if hasPrivacyFence(fd) {
            // Another instance can still be private after its consent write
            // failed, even though this scanner sees privacy off on disk.
            guard let unlockedFence = lockPrivacyFence(fd, mode: LOCK_EX) else { return false }
            fence = unlockedFence
        }
        guard consent(fd)?.costData.privacyModeEnabled == false, removeInbox(fd, home: home) else { return false }
        if fence != nil, unlinkat(fd, privacyFence, 0) != 0 { return false }
        pendingPrivacyDiscards.remove(home)
        return true
    }

    package static func epoch(_ home: String) -> UInt64 { gate.withLock { epochs[home, default: 0] } }

    package static func commit(home: String, epoch: UInt64, requireEnabled: Bool = true, _ body: () throws -> Void) throws {
        try gate.withLock {
            guard !privateHomes.contains(home), !pendingPrivacyDiscards.contains(home),
                  epochs[home, default: 0] == epoch else { throw CancellationError() }
            let fd = directory(home)
            guard fd >= 0 else { throw CancellationError() }
            defer { close(fd) }
            guard flock(fd, LOCK_SH | LOCK_NB) == 0, allowed(fd, requireEnabled: requireEnabled)
            else { throw CancellationError() }
            try body()
        }
    }

    private static func directory(_ home: String) -> Int32 {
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

    private static func temporaries(_ home: String) -> [String] {
        let base = URL(fileURLWithPath: home).appendingPathComponent(".vibebar")
        let prefix = file + ".tmp-"
        return ((try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []).filter {
            $0.hasPrefix(prefix) && UUID(uuidString: String($0.dropFirst(prefix.count))) != nil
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

    // Busy database: publish a synced, complete envelope without waiting on
    // SQLite. Readers take the directory lock exclusively only for cleanup.
    private static func reserve(_ row: Envelope, fd: Int32) -> Bool {
        let tmp = file + ".tmp-" + row.revision
        guard let bytes = try? JSONEncoder().encode(row) else { return false }
        let out = openat(fd, tmp, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard out >= 0 else { return false }
        defer { close(out); unlinkat(fd, tmp, 0) }
        guard bytes.withUnsafeBytes({ Darwin.write(out, $0.baseAddress!, $0.count) }) == bytes.count,
              fsync(out) == 0 else { return false }
        for name in reserves {
            if renameatx_np(fd, tmp, fd, name, UInt32(RENAME_EXCL)) == 0 { return true }
            if errno != EEXIST { break }
        }
        return false
    }

    package static func append(_ turn: GrokDesktopTurn, home: String, date: Date = Date(), maximum: Int = capacity) {
        guard turn.valid else { return }
        inboxLock.lock()
        defer { inboxLock.unlock() }
        let fd = directory(home)
        guard fd >= 0 else { return }
        defer { close(fd) }
        // Recheck consent after scanner maintenance or a privacy erase.
        guard allowed(fd, collecting: true), lockInbox(fd, mode: LOCK_SH), allowed(fd, collecting: true)
        else { return }
        guard let row = try? Envelope(turn, home: home, date: date) else { mark(fd); return }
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
        guard gate.withLock({ finishDirectoryPrivacyDiscard(home) && finishPrivacyDiscard(fd, home: home) }),
              allowed(fd, requireEnabled: false) else { return page }
        let maintenance = after == 0 && flock(fd, LOCK_EX | LOCK_NB) == 0
        guard maintenance || lockInbox(fd, mode: LOCK_SH), allowed(fd, requireEnabled: false) else { return page }
        let enabled = allowed(fd)
        var complete = after != 0 || maintenance
        let files = maintenance ? outstanding(fd, home: home) : []
        guard let db = database(fd, create: !files.isEmpty, recover: maintenance,
                                onRecovery: { page.recovered = true }) else {
            page.complete = complete && files.isEmpty && faccessat(fd, file, F_OK, 0) != 0 && errno == ENOENT
            return page
        }
        defer { db.close() }
        if maintenance {
            // The exclusive snapshot excludes live temporary writers. Allow
            // producers back in before the per-record synchronous commits.
            guard flock(fd, LOCK_SH) == 0 else { return page }
            for name in files {
                let bytes = readFile(fd, name, maximum: 8192)
                guard let row = try? JSONDecoder().decode(Envelope.self, from: bytes) else {
                    if name.hasPrefix(file + ".tmp-") { unlinkat(fd, name, 0) }
                    continue
                }
                if store(row, db: db, maximum: capacity) == true { unlinkat(fd, name, 0) }
                else { complete = false }
            }
            if faccessat(fd, marker, F_OK, 0) == 0, flock(fd, LOCK_EX | LOCK_NB) == 0 {
                clearMarkerIfEmpty(db, fd: fd, home: home)
                guard flock(fd, LOCK_SH) == 0 else { return page }
            }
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

    @discardableResult
    package static func acknowledge(_ page: Page, home: String) -> Int {
        inboxLock.lock()
        defer { inboxLock.unlock() }
        guard !page.revisions.isEmpty else { return 0 }
        let fd = directory(home)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        guard lockInbox(fd, mode: LOCK_SH), let db = database(fd, create: false) else { return 0 }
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
                if faccessat(fd, marker, F_OK, 0) == 0, flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    clearMarkerIfEmpty(db, fd: fd, home: home)
                }
                return count
            default: return 0
            }
        }
    }

    private static func outstanding(_ fd: Int32, home: String) -> [String] {
        reserves.filter { faccessat(fd, $0, F_OK, AT_SYMLINK_NOFOLLOW) == 0 } + temporaries(home)
    }

    private static func clearMarkerIfEmpty(_ db: TimelineSQLite, fd: Int32, home: String) {
        guard faccessat(fd, marker, F_OK, 0) == 0,
              outstanding(fd, home: home).isEmpty, let query = db.prepare("SELECT 1 FROM inbox LIMIT 1") else { return }
        defer { sqlite3_finalize(query) }
        if sqlite3_step(query) == SQLITE_DONE { unlinkat(fd, marker, 0) }
    }

    @discardableResult
    package static func erase(home: String) -> Bool {
        inboxLock.lock()
        defer { inboxLock.unlock() }
        return gate.withLock {
            epochs[home, default: 0] &+= 1
            if let locked = privacyDirectoryLocks[home] { return removeInbox(locked, home: home) }
            let fd = directory(home)
            guard fd >= 0 else { return errno == ENOENT }
            defer { close(fd) }
            guard lockInbox(fd, mode: LOCK_EX) else { return false }
            return removeInbox(fd, home: home)
        }
    }

    private static func removeInbox(_ fd: Int32, home: String) -> Bool {
        var removed = true
        for name in reserves + quarantine + temporaries(home) + [file, file + "-journal", marker] {
            if unlinkat(fd, name, 0) != 0 && errno != ENOENT { removed = false }
        }
        return removed
    }
}
