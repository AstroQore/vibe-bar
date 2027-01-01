import Darwin
import Foundation
import SQLite3

public actor SyncStore {
    private typealias Value = SyncDatabase.Value

    package enum Phase: Int64 { case staged, visible, writer }

    package struct Pending: Sendable {
        package let collection: String
        package let body: Data
        package let plaintext: Data

        package init(collection: String, body: Data, plaintext: Data) {
            self.collection = collection
            self.body = body
            self.plaintext = plaintext
        }
    }

    private let directory: URL
    package var databaseURL: URL { directory.appendingPathComponent("sync.sqlite3") }
    private var database: SyncDatabase?
    /// The accepted totals as last decoded, with the bytes they came from.
    private var acceptedUsage: (body: Data, result: SyncUsageSummary.PublishedResult)?
    private var lastUsageSummaryDrain: (roster: String, cursor: String)?
    private var lock: SyncIdentityLock?
    private static let version: Int32 = 1

    /// Tables a host keeps beside the protocol's own. They live in the same
    /// database so a feed page and the indexes over it commit together.
    public struct Extras: Sendable {
        package let prepare: @Sendable (SyncDatabase) throws -> Void
        package let leave: String
        /// Collection name to the index table whose row for an owner is
        /// dropped when records an older build could not read are decoded.
        package let projectionReplay: @Sendable (isolated SyncStore, SyncJSON) throws -> Bool?
        package let claimReplay: @Sendable (isolated SyncStore, SyncJSON) throws -> Bool
        package let rereadIndexes: [String: String]

        public init(prepare: @escaping @Sendable (SyncDatabase) throws -> Void = { _ in }, leave: String = "",
                    rereadIndexes: [String: String] = [:],
                    claimReplay: @escaping @Sendable (isolated SyncStore, SyncJSON) throws -> Bool = { _, _ in false },
                    projectionReplay: @escaping @Sendable (isolated SyncStore, SyncJSON) throws -> Bool? = { _, _ in nil }) {
            self.prepare = prepare
            self.leave = leave
            self.rereadIndexes = rereadIndexes
            self.claimReplay = claimReplay
            self.projectionReplay = projectionReplay
        }
    }

    private let disabled: @Sendable () -> Bool
    private let extras: Extras

    /// `directory` holds `sync.sqlite3` and its lock; it is created owner-only.
    public init(directory: URL, extras: Extras = Extras(), disabled: @escaping @Sendable () -> Bool = { false }) {
        self.directory = directory
        self.extras = extras
        self.disabled = disabled
    }

    package func exists() -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("sync.sqlite3").path)
    }

    package func open() throws {
        guard !disabled() else { throw SyncStoreError.disabled }
        guard database == nil else { return }
        let url = directory.appendingPathComponent("sync.sqlite3")
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            let reader = try SyncDatabase(url: url, flags: SQLITE_OPEN_READONLY)
            let version = Int32(try reader.all("PRAGMA user_version").first?.first?.int ?? -1)
            if version != Self.version {
                let empty = try version == 0 && reader.all("SELECT name FROM sqlite_master LIMIT 1").isEmpty
                guard empty else { throw SyncStoreError.schema(version) }
            }
        }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.ownerOnly(directory, mode: 0o700, flags: O_RDONLY | O_DIRECTORY)
        let lock = try SyncIdentityLock(directory.appendingPathComponent("identity.lock"))
        try Self.ownerOnly(url, mode: 0o600, flags: O_RDWR | O_CREAT)
        for suffix in ["-wal", "-shm"] {
            let sidecar = directory.appendingPathComponent(url.lastPathComponent + suffix)
            try Self.ownerOnly(sidecar, mode: 0o600, flags: O_RDONLY, optional: true)
        }
        let db = try SyncDatabase(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        let version = Int32(try db.all("PRAGMA user_version").first?.first?.int ?? -1)
        if version == 0 {
            guard try db.all("SELECT name FROM sqlite_master LIMIT 1").isEmpty else { throw SyncStoreError.schema(version) }
            try db.transaction {
                try db.exec(Self.schema)
                try db.exec("PRAGMA user_version = \(Self.version)")
            }
        } else if version != Self.version {
            throw SyncStoreError.schema(version)
        }
        // SQLite inherits the database mode when it creates WAL sidecars.
        try db.exec("PRAGMA journal_mode = WAL; PRAGMA synchronous = FULL; PRAGMA secure_delete=ON")
        try db.exec(Self.rangeTimeSchema)
        try db.exec("""
            CREATE TABLE IF NOT EXISTS quota_receipts (
                owner TEXT NOT NULL, head INTEGER NOT NULL, received INTEGER NOT NULL, accounts BLOB NOT NULL,
                PRIMARY KEY(owner,head)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS quota_receipt_gaps (
                owner TEXT PRIMARY KEY, head INTEGER NOT NULL, received INTEGER NOT NULL
            ) WITHOUT ROWID;
            """)
        try extras.prepare(db)
        try db.exec("""
            CREATE TABLE IF NOT EXISTS usage_published (
              id TEXT PRIMARY KEY, digest BLOB NOT NULL, acknowledged_at INTEGER NOT NULL
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS usage_published_projects (
              id TEXT PRIMARY KEY, body BLOB NOT NULL
            ) WITHOUT ROWID
            """)
        try db.exec("""
            CREATE TABLE IF NOT EXISTS usage_summary_accepted (
              workspace TEXT PRIMARY KEY, body BLOB NOT NULL
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS usage_projector_runs (
              workspace TEXT NOT NULL, device TEXT NOT NULL, claim TEXT NOT NULL, body BLOB NOT NULL,
              PRIMARY KEY(workspace,device,claim)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS usage_projector_publications (
              workspace TEXT NOT NULL, device TEXT NOT NULL, claim TEXT NOT NULL, body BLOB NOT NULL,
              PRIMARY KEY(workspace,device,claim)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS usage_projector_acknowledged (
              workspace TEXT NOT NULL, device TEXT NOT NULL, claim TEXT NOT NULL,
              record_id TEXT NOT NULL, digest TEXT NOT NULL, PRIMARY KEY(workspace,device,claim,record_id)
            ) WITHOUT ROWID
            """)
        try db.exec(Self.usagePublicationJournalSchema)
        try db.exec("CREATE TABLE IF NOT EXISTS library_state (key TEXT PRIMARY KEY, bytes BLOB NOT NULL) WITHOUT ROWID")
        self.lock = lock
        database = db
    }

    private static func ownerOnly(_ url: URL, mode: mode_t, flags: Int32, optional: Bool = false) throws {
        let descriptor = Darwin.open(url.path, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode)
        if descriptor < 0, optional, errno == ENOENT { return }
        guard descriptor >= 0 else { throw SyncStoreError.sqlite(errno) }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw SyncStoreError.sqlite(errno) }
        let expected = flags & O_DIRECTORY == 0 ? S_IFREG : S_IFDIR
        guard info.st_mode & S_IFMT == expected else { throw SyncStoreError.sqlite(EINVAL) }
        guard fchmod(descriptor, mode) == 0 else { throw SyncStoreError.sqlite(errno) }
    }

    private var usageReadConnections: [WeakUsageRead] = []

    package func openUsageReadConnection(disabled readerDisabled: @escaping @Sendable () -> Bool) throws -> SyncUsageReadConnection {
        let storeDisabled = disabled
        let connection = try SyncUsageReadConnection(url: databaseURL, disabled: { storeDisabled() || readerDisabled() })
        usageReadConnections.removeAll { $0.value == nil }
        usageReadConnections.append(WeakUsageRead(value: connection))
        return connection
    }

    package func closeUsageReadConnections() {
        for entry in usageReadConnections { entry.value?.close() }
        usageReadConnections.removeAll()
    }

    package func close() {
        closeUsageReadConnections()
        database = nil
        acceptedUsage = nil
        lock = nil
        lastUsageSummaryDrain = nil
    }

    package func db() throws -> SyncDatabase {
        try open()
        guard let database else { throw SyncStoreError.disabled }
        return database
    }

    private static let schema = """
        CREATE TABLE metadata (key TEXT PRIMARY KEY, body BLOB NOT NULL) WITHOUT ROWID;
        CREATE TABLE rosters (version INTEGER PRIMARY KEY, body BLOB NOT NULL);
        CREATE TABLE packets (
          collection TEXT, generation INTEGER, recipient TEXT, body BLOB NOT NULL,
          PRIMARY KEY (collection,generation,recipient)
        ) WITHOUT ROWID;
        CREATE TABLE streams (
          collection TEXT, owner TEXT, candidate BLOB, verified BLOB, visible BLOB,
          state TEXT, dirty INTEGER NOT NULL DEFAULT 1,
          PRIMARY KEY (collection,owner)
        ) WITHOUT ROWID;
        CREATE INDEX dirty_streams ON streams(dirty) WHERE dirty=1;
        CREATE TABLE records (
          phase INTEGER, collection TEXT, owner TEXT, bucket INTEGER, key BLOB,
          head INTEGER NOT NULL, generation INTEGER NOT NULL, digest_entry BLOB NOT NULL,
          body BLOB NOT NULL, payload BLOB, dirty INTEGER NOT NULL,
          PRIMARY KEY (phase,collection,owner,bucket,key)
        ) WITHOUT ROWID;
        CREATE INDEX staged_pending_digest ON records(phase,collection,owner,bucket) WHERE dirty=2;
        CREATE INDEX staged_pending_visibility ON records(phase,collection,owner,bucket) WHERE dirty=1;
        CREATE INDEX record_heads ON records(phase,collection,owner,head);
        CREATE TABLE buckets (
          phase INTEGER, collection TEXT, owner TEXT, bucket INTEGER, hash BLOB NOT NULL, count INTEGER NOT NULL,
          PRIMARY KEY (phase,collection,owner,bucket)
        ) WITHOUT ROWID;
        CREATE TABLE writers (collection TEXT PRIMARY KEY, head BLOB NOT NULL) WITHOUT ROWID;
        CREATE TABLE outbox (collection TEXT PRIMARY KEY, body BLOB NOT NULL, plaintext BLOB NOT NULL) WITHOUT ROWID;
        """

    package func hasLegacyUsageJournal() throws -> Bool {
        let db = try db()
        guard !(try db.all("SELECT 1 FROM sqlite_master WHERE name='usage_legacy_journal_plan'")).isEmpty else {
            return false
        }
        return !(try db.all("SELECT 1 FROM usage_legacy_journal_plan WHERE id=1")).isEmpty
    }

    package func hasBlockingLegacyUsageJournal(in scope: SyncScope) throws -> Bool {
        guard try hasLegacyUsageJournal() else { return false }
        let db = try db()
        let writer = try head(scope, phase: .writer)
        guard let bytes = try db.all("SELECT body FROM usage_legacy_journal_plan WHERE id=1").first?.first?.bytes else {
            return false
        }
        let plan = try SyncJSON.parse(bytes)
        let binding: SyncJSON = .array([.string(scope.workspace), .string(scope.owner), .int(writer?.base ?? 0)])
        if plan["binding"] != binding {
            try db.transaction {
                try db.exec("DELETE FROM usage_legacy_journal; DELETE FROM usage_legacy_journal_plan;")
            }
            return false
        }
        guard plan["parked"] == .bool(true), let parkedHead = plan["parked_head"]?.number,
              let writer, writer.number >= parkedHead else { return true }
        return false
    }

    package func metadata(_ key: String) throws -> SyncJSON? {
        try Self.metadata(db(), key)
    }

    package func setMetadata(_ key: String, _ value: SyncJSON?) throws {
        try Self.setMetadata(db(), key, value)
    }

    package func setMetadata(_ values: [(String, SyncJSON?)]) throws {
        let db = try db()
        try db.transaction {
            for (key, value) in values { try Self.setMetadata(db, key, value) }
        }
    }

    private static func metadata(_ db: SyncDatabase, _ key: String) throws -> SyncJSON? {
        try db.all("SELECT body FROM metadata WHERE key=?", [.text(key)]).first?.first?.bytes.map(SyncJSON.parse)
    }

    private static func setMetadata(_ db: SyncDatabase, _ key: String, _ value: SyncJSON?) throws {
        if let value {
            try db.run("INSERT OR REPLACE INTO metadata VALUES (?,?)", [.text(key), .bytes(value.encoded())])
        } else {
            try db.run("DELETE FROM metadata WHERE key=?", [.text(key)])
        }
    }

    private static let retiredKey = "retired_identities"

    private static func retiredAccounts(_ db: SyncDatabase) throws -> Set<String> {
        let value = try metadata(db, retiredKey)
        return try Set((value?.list("invalid_identity") ?? []).map { try $0.uuid() })
    }

    private static func setRetiredAccounts(_ accounts: Set<String>, in db: SyncDatabase) throws {
        let value: SyncJSON? = accounts.isEmpty ? nil : .array(accounts.sorted().map(SyncJSON.string))
        try setMetadata(db, retiredKey, value)
    }

    package func retiredAccounts() throws -> Set<String> { try Self.retiredAccounts(db()) }

    /// Mark a newly allocated account for cleanup before touching the vault.
    /// The marker is removed in the same transaction that installs its configuration.
    package func stageNewAccount(_ account: String) throws {
        let db = try db()
        try db.transaction {
            var retired = try Self.retiredAccounts(db)
            retired.insert(account)
            try Self.setRetiredAccounts(retired, in: db)
        }
    }

    package func activateAccount(_ account: String, metadata: [(String, SyncJSON?)]) throws {
        let db = try db()
        try db.transaction {
            for (key, value) in metadata { try Self.setMetadata(db, key, value) }
            var retired = try Self.retiredAccounts(db)
            retired.remove(account)
            try Self.setRetiredAccounts(retired, in: db)
        }
    }

    /// The old account is unreachable from this store after a single
    /// transaction, even if the vault is locked or the process exits.
    package func saveSummaryChoice(workspace: String, device: String, enabled: Bool) throws {
        let db = try db()
        try db.transaction {
            let configuration = try Self.metadata(db, "configuration")
            try syncRequire(configuration?["workspace"] == .string(workspace) &&
                            configuration?["device"] == .string(device), "usage_scope_changed")
            try Self.setMetadata(db, "usage_local_off", enabled ? nil : .bool(true))
            try Self.setMetadata(db, "usage_enabled/\(workspace)/\(device)", .bool(enabled))
        }
    }

    package func leaveWorkspace() throws {
        closeUsageReadConnections()
        let db = try db()
        try db.transaction {
            var retired = try Self.retiredAccounts(db)
            if let value = try Self.metadata(db, "configuration")?["account"], let account = try? value.uuid() {
                retired.insert(account)
            }
            var optedOut = try Self.metadata(db, "usage_local_off") == .bool(true)
            if let config = try Self.metadata(db, "configuration"),
               let workspace = config["workspace"]?.text, let device = config["device"]?.text,
               try Self.metadata(db, "usage_enabled/\(workspace)/\(device)") == .bool(false) {
                optedOut = true
            }
            try db.exec("""
                DELETE FROM metadata;
                DELETE FROM library_state;
                DELETE FROM rosters;
                DELETE FROM packets;
                DELETE FROM streams;
                DELETE FROM records;
                DELETE FROM buckets;
                DELETE FROM writers;
                DELETE FROM outbox;
                DELETE FROM usage_published;
                DELETE FROM usage_published_projects;
                DELETE FROM usage_summary_accepted;
                DELETE FROM usage_projector_runs;
                DELETE FROM usage_projector_publications;
                DELETE FROM usage_projector_acknowledged;
                DELETE FROM usage_publication_journal;
                DELETE FROM sync_range_times;
                DELETE FROM quota_receipts;
                DELETE FROM quota_receipt_gaps;
                """)
            if !extras.leave.isEmpty { try db.exec(extras.leave) }
            if optedOut { try Self.setMetadata(db, "usage_local_off", .bool(true)) }
            try Self.setRetiredAccounts(retired, in: db)
        }
    }

    package func purgeRetiredWAL() throws {
        let row = try db().all("PRAGMA wal_checkpoint(TRUNCATE)").first
        guard row?.first?.int == 0 else { throw SyncStoreError.sqlite(SQLITE_BUSY) }
    }

    package func didRemoveRetiredAccount(_ account: String) throws {
        let db = try db()
        try db.transaction {
            var retired = try Self.retiredAccounts(db)
            retired.remove(account)
            try Self.setRetiredAccounts(retired, in: db)
        }
    }

    package func pin(genesis: String) throws -> SyncRosterPin {
        let db = try db()
        var pin = try SyncRosterPin(genesis: genesis)
        for row in try db.all("SELECT body FROM rosters ORDER BY version") {
            _ = try pin.observe(SyncJSON.parse(row[0].bytes!))
        }
        try syncRequire(try Self.metadata(db, "roster_fork") != .bool(true), "roster_fork")
        return pin
    }

    package func install(_ pin: SyncRosterPin, metadata: [(String, SyncJSON?)]) throws {
        let db = try db()
        try db.transaction {
            for roster in pin.history.values {
                try db.run("INSERT OR IGNORE INTO rosters VALUES (?,?)", [.int(roster.version), .bytes(roster.wire.encoded())])
            }
            for (key, value) in metadata { try Self.setMetadata(db, key, value) }
        }
    }

    @discardableResult
    package func persist(_ roster: SyncRoster) throws -> Set<String> {
        let db = try db()
        return try db.transaction {
            try Self.insertRoster(db, roster)
            return try Self.clearRevokedIncompleteStreams(db, roster: roster)
        }
    }

    private static func insertRoster(_ db: SyncDatabase, _ roster: SyncRoster) throws {
        try db.run("INSERT OR IGNORE INTO rosters VALUES (?,?)",
                   [.int(roster.version), .bytes(roster.wire.encoded())])
    }

    /// Check signed last checkpoints using indexed stream lookups.
    private static func clearRevokedIncompleteStreams(_ db: SyncDatabase, roster: SyncRoster) throws -> Set<String> {
        var removed = Set<String>()
        for owner in roster.devices.values where !owner.active {
            for (collection, last) in owner.last ?? [:] {
                let scope = SyncScope(workspace: roster.workspace, collection: collection, owner: owner.id)
                guard let bytes = try db.all("""
                    SELECT verified FROM streams WHERE collection=? AND owner=? AND visible IS NOT NULL
                    """, Self.scope(scope)).first?.first?.bytes else { continue }
                let verified = try SyncHead(SyncJSON.parse(bytes))
                if !verified.complete, verified.checkpoint == last {
                    try clearVisibleStream(db, scope: scope)
                    removed.insert(collection)
                }
            }
        }
        return removed
    }

    private static func clearVisibleStream(_ db: SyncDatabase, scope: SyncScope) throws {
        let keys = Self.scope(scope)
        let prefix = [.int(Phase.visible.rawValue)] + keys
        try db.run("DELETE FROM records WHERE phase=? AND collection=? AND owner=?", prefix)
        try db.run("DELETE FROM buckets WHERE phase=? AND collection=? AND owner=?", prefix)
        try db.run("UPDATE streams SET visible=NULL WHERE collection=? AND owner=?", keys)
    }

    package func packets(recipient: String) throws -> [SyncKeyPacket] {
        try db().all("SELECT body FROM packets WHERE recipient=?", [.text(recipient)]).map {
            try SyncKeyPacket(SyncJSON.parse($0[0].bytes!))
        }
    }

    package func cursor() throws -> String { try metadata("cursor")?.text ?? "0" }

    /// Bump when this build starts reading a payload an earlier build stored
    /// as unreadable.
    package static let payloadReaderFormat = 6
    package static var payloadReader: String {
        "\(payloadReaderFormat)/\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "")"
    }

    /// A record this build cannot read is kept with no payload, and only new
    /// records are decoded. After an upgrade, the records an older build could
    /// not read would stay unread for good, so decode them once per build and
    /// have their indexes read the owner again.
    package func rereadUnreadable(reader: String = SyncStore.payloadReader, local: String,
                          decode: @Sendable (SyncRecord) throws -> SyncJSON?) throws -> Set<String> {
        let db = try db()
        guard try Self.metadata(db, "payload_reader") != .string(reader) else { return [] }
        var changed = Set<String>()
        do {
            try db.transaction {
                for collection in [SyncCollection.usage, SyncCollection.usageSummary, SyncCollection.session] {
                    let staged = collection == SyncCollection.session ? Phase.visible : .staged
                    // Older readers cached new subject-keyed hours as rejected.
                    // Select the local marker by its canonical JSON prefix.
                    let marker = Data(#"{"kind":"local_legacy_part_rejected","#.utf8)
                    let recheck = collection == SyncCollection.usage ? " OR substr(payload,1,?)=?" : ""
                    let bindings: [Value] = [.int(Phase.visible.rawValue), .int(staged.rawValue), .text(collection), .text(local)]
                        + (recheck.isEmpty ? [] : [.int(Int64(marker.count)), .bytes(marker)])
                    let rows = try db.all("""
                        SELECT owner,bucket,key,head,body,phase,payload FROM records
                        WHERE phase IN (?,?) AND collection=? AND owner<>? AND (payload IS NULL\(recheck))
                        """, bindings)
                    var owners = Set<String>()
                    let consentRoster: SyncRoster?
                    if collection == SyncCollection.usageSummary, !rows.isEmpty {
                        consentRoster = try db.all("SELECT body FROM rosters ORDER BY version DESC LIMIT 1")
                            .first?.first?.bytes.map { try SyncRoster(SyncJSON.parse($0)) }
                    } else {
                        consentRoster = nil
                    }
                    var consentSubjects = Set<String>()
                    for row in rows {
                        try Task.checkCancellation()
                        guard let owner = row[0].text, let body = row[4].bytes,
                              let record = try? SyncRecord(SyncJSON.parse(body)) else { continue }
                        let payload: Data?
                        do {
                            payload = try decode(record)?.encoded()
                        } catch let error as SyncProtocolError where error.code == "keys_unavailable" {
                            throw error
                        } catch {
                            continue
                        }
                        guard let payload, payload != row[6].bytes else { continue }
                        // Session keeps its existing visible-led repair:
                        // update its corresponding staged copy as well.
                        let otherPhase = collection == SyncCollection.session ? Value.int(Phase.staged.rawValue) : row[5]
                        try db.run("""
                            UPDATE records SET payload=?
                            WHERE phase IN (?,?) AND collection=? AND owner=? AND bucket=? AND key=? AND head=? AND payload IS ?
                            """, [.bytes(payload), row[5], otherPhase, .text(collection), row[0], row[1], row[2], row[3], row[6]])
                        if row[5].int == Phase.visible.rawValue {
                            owners.insert(owner)
                            if consentRoster != nil, let subject = Self.consentControlSubject(payload) {
                                consentSubjects.insert(subject)
                            }
                        }
                    }
                    if let consentRoster {
                        try Self.latchVerifiedUsageWithdrawals(db, roster: consentRoster, device: local, subjects: consentSubjects)
                    }
                    for owner in owners {
                        guard let table = extras.rereadIndexes[collection] else { continue }
                        try db.run("DELETE FROM \(table) WHERE owner=?", [.text(owner)])
                    }
                    if !owners.isEmpty { changed.insert(collection) }
                }
                try Self.setMetadata(db, "payload_reader", .string(reader))
            }
        } catch let error as SyncProtocolError where error.code == "keys_unavailable" {
            return []
        }
        return changed
    }

    package func apply(_ page: SyncFeedPage, workspace: String, device: String, pin suppliedPin: SyncRosterPin,
               floors: [String: [String: SyncCheckpoint]], canRead: Bool = true, receivedAt: Int64 = 0,
               decode: @Sendable (SyncRecord) throws -> SyncJSON?) throws -> SyncRosterPin {
        try applyReportingChanges(page, workspace: workspace, device: device, pin: suppliedPin, floors: floors,
                                  canRead: canRead, receivedAt: receivedAt, decode: decode).pin
    }

    package func applyReportingChanges(_ page: SyncFeedPage, workspace: String, device: String, pin suppliedPin: SyncRosterPin,
               floors: [String: [String: SyncCheckpoint]], canRead: Bool = true, receivedAt: Int64 = 0,
               decode: @Sendable (SyncRecord) throws -> SyncJSON?) throws -> (pin: SyncRosterPin, removed: Set<String>) {
        let db = try db()
        var pin = suppliedPin
        var rewinding = false
        var removed = Set<String>()
        do {
            return try db.transaction {
                for change in page.changes {
                    switch change.kind {
                    case .roster:
                        let previous = pin.latest
                        let roster = try SyncRoster(change.object)
                        try syncRequire(roster.workspace == workspace, "wrong_workspace")
                        if try pin.observe(change.object) == .pinned {
                            try Self.insertRoster(db, roster)
                            removed.formUnion(try Self.clearRevokedIncompleteStreams(db, roster: roster))
                        }
                        if let before = previous?.devices[device], let after = pin.latest?.devices[device] {
                            rewinding = rewinding || after.grants.keys.contains { after.reads($0) && !before.reads($0) }
                        }
                    case .keyPacket:
                        let packet = try SyncKeyPacket(change.object)
                        try syncRequire(packet.workspace == workspace && packet.index.recipient == device, "wrong_recipient")
                        try db.run("INSERT OR REPLACE INTO packets VALUES (?,?,?,?)",
                                   [.text(packet.index.collection), .int(packet.index.generation),
                                    .text(packet.index.recipient), .bytes(packet.wire.encoded())])
                    case .head:
                        let head = try SyncHead(change.object)
                        try syncRequire(head.scope.workspace == workspace, "wrong_workspace")
                        let scope = Self.scope(head.scope)
                        try db.run("""
                            INSERT INTO streams(collection,owner,candidate) VALUES (?,?,?)
                            ON CONFLICT(collection,owner) DO UPDATE SET candidate=excluded.candidate,dirty=1
                            """, scope + [.bytes(head.wire.encoded())])
                    case .record:
                        let record = try SyncRecord(change.object)
                        try syncRequire(record.scope.workspace == workspace, "wrong_workspace")
                        try syncRequire(canRead, "read_grant")
                        try db.run("INSERT OR IGNORE INTO streams(collection,owner) VALUES (?,?)", Self.scope(record.scope))
                        try db.run("UPDATE streams SET dirty=1 WHERE collection=? AND owner=?", Self.scope(record.scope))
                        if record.scope.collection == SyncCollection.quota, record.scope.owner != device,
                           receivedAt > 0 {
                            try Self.noteSupersededQuotaVersion(db, record: record, at: receivedAt)
                        }
                        if try !Self.holdsDecoded(db, record: record) { try Self.put(db, phase: .staged, record: record) }
                    }
                }
                if page.drained && canRead {
                    // Older readers may have pinned a revocation without
                    // clearing the stream, even when the feed is now empty.
                    let repair = "revoked_incomplete_visibility_v1"
                    if let roster = pin.latest, try Self.metadata(db, repair) == nil {
                        removed.formUnion(try Self.clearRevokedIncompleteStreams(db, roster: roster))
                        try Self.setMetadata(db, repair, .bool(true))
                    }
                    for (owner, scopes) in floors {
                        for collection in scopes.keys where pin.latest?.devices[device]?.reads(collection) == true {
                            try db.run("INSERT OR IGNORE INTO streams(collection,owner) VALUES (?,?)",
                                       [.text(collection), .text(owner)])
                        }
                    }
                    let dirty = try db.all("SELECT collection,owner,candidate,verified,visible FROM streams WHERE dirty=1")
                    var consentSubjects = Set<String>()
                    for row in dirty {
                        let scope = SyncScope(workspace: workspace, collection: row[0].text!, owner: row[1].text!)
                        guard pin.latest?.devices[device]?.reads(scope.collection) == true else { continue }
                        if try Self.drain(db, scope: scope, candidate: row[2].bytes, verified: row[3].bytes,
                                          visible: row[4].bytes, floor: floors[scope.owner]?[scope.collection],
                                          pin: pin, quotaReceiptAt: scope.owner == device ? 0 : receivedAt, decode: decode) {
                            removed.insert(scope.collection)
                        }
                        if scope.collection == SyncCollection.usageSummary,
                           let visible = try db.all("SELECT visible FROM streams WHERE collection=? AND owner=?", Self.scope(scope))
                               .first?.first?.bytes, visible != row[4].bytes,
                           let publisher = pin.latest?.devices[scope.owner], publisher.kind == .full {
                            let head = try SyncHead(SyncJSON.parse(visible))
                            let prior = try row[4].bytes.map { try SyncHead(SyncJSON.parse($0)).number } ?? 0
                            let records = try db.all("""
                                SELECT payload FROM records WHERE phase=? AND collection=? AND owner=?
                                    AND head>? AND head<=? AND payload IS NOT NULL
                                """, [.int(Phase.visible.rawValue)] + Self.scope(scope) + [.int(prior), .int(head.number)])
                            consentSubjects.formUnion(records.compactMap { $0[0].bytes.flatMap(Self.consentControlSubject) })
                            // Older retained consents from a revoked publisher
                            // become eligible when its signed last turns visible,
                            // even if this head changes no control records.
                            if !publisher.active, publisher.last?[scope.collection] == head.checkpoint {
                                try Self.collectVisibleConsentSubjects(db, owner: scope.owner, into: &consentSubjects)
                            }
                        }
                        if scope.owner != device, let candidate = row[2].bytes, candidate != row[4].bytes,
                           receivedAt > 0,
                           try db.all("SELECT visible FROM streams WHERE collection=? AND owner=?", Self.scope(scope))
                                .first?.first?.bytes == candidate {
                            try Self.recordArrival(db, collection: scope.collection, at: receivedAt)
                        }
                    }
                    // This is inbound verification state, including when
                    // publishing is disabled. Reopening the feature must
                    // see withdrawals already applied by the transport.
                    if let roster = pin.latest {
                        try Self.latchVerifiedUsageWithdrawals(db, roster: roster, device: device, subjects: consentSubjects)
                    }
                }
                try Self.setMetadata(db, "cursor", .string(rewinding ? "0" : page.next))
                return (pin, removed)
            }
        } catch let error as SyncProtocolError where error.code == "roster_fork" {
            try Self.setMetadata(db, "roster_fork", .bool(true))
            throw error
        }
    }

    private static func scope(_ scope: SyncScope) -> [Value] { [.text(scope.collection), .text(scope.owner)] }

    private static func put(_ db: SyncDatabase, phase: Phase, record: SyncRecord) throws {
        try db.run("INSERT OR REPLACE INTO records VALUES (?,?,?,?,?,?,?,?,?,NULL,?)",
                   [.int(phase.rawValue)] + scope(record.scope) + [.int(Int64(record.bucket)), .bytes(record.key),
                    .int(record.number), .int(record.generation), .bytes(record.commitment), .bytes(record.bytes),
                    .int(phase == .staged ? 2 : 0)])
    }

    /// A new read grant replays the whole feed. A record already staged with
    /// the same bytes and a decoded payload needs neither decryption nor a
    /// rewrite; its bucket digest still answers to the signed head.
    private static func holdsDecoded(_ db: SyncDatabase, record: SyncRecord) throws -> Bool {
        try !db.all("""
            SELECT 1 FROM records WHERE phase=? AND collection=? AND owner=? AND bucket=? AND key=?
                AND head=? AND payload IS NOT NULL AND body=?
            """, [.int(Phase.staged.rawValue)] + scope(record.scope)
                + [.int(Int64(record.bucket)), .bytes(record.key), .int(record.number), .bytes(record.bytes)]).isEmpty
    }

    private static func digest(_ db: SyncDatabase, phase: Phase, scope: SyncScope, dirty: Set<Int>,
                               replacing: [SyncRecord] = [], reset: Bool = false, base: Int64 = 0,
                               save: Bool = true) throws -> SyncBucketDigest {
        let prefix: [Value] = [.int(phase.rawValue)] + Self.scope(scope)
        var result = SyncBucketDigest()
        if !reset {
            for row in try db.all("SELECT bucket,hash,count FROM buckets WHERE phase=? AND collection=? AND owner=?", prefix) {
                result.set(bucket: Int(row[0].int!), hash: row[1].bytes!, count: Int(row[2].int!))
            }
        }
        let replacements = Dictionary(grouping: replacing, by: \.bucket)
        for bucket in dirty {
            var entries: [Data: Data] = [:]
            let keys = prefix + [.int(Int64(bucket))]
            if !reset {
                let rows = try db.all("""
                    SELECT key,digest_entry FROM records
                    WHERE phase=? AND collection=? AND owner=? AND bucket=? AND head>=? ORDER BY key
                    """, keys + [.int(base)])
                for row in rows { entries[row[0].bytes!] = row[1].bytes! }
            }
            for record in replacements[bucket] ?? [] { entries[record.key] = record.commitment }
            let ordered = entries.sorted { $0.key.lexicographicallyPrecedes($1.key) }.map(\.value)
            result.refresh(bucket: bucket, entries: ordered)
            if save {
                try db.run("INSERT OR REPLACE INTO buckets VALUES (?,?,?,?,?,?)",
                           keys + [.bytes(result.hashes[bucket]), .int(Int64(ordered.count))])
            }
        }
        return result
    }

    private static func drain(_ db: SyncDatabase, scope: SyncScope, candidate: Data?, verified: Data?, visible: Data?,
                              floor: SyncCheckpoint?, pin: SyncRosterPin,
                              quotaReceiptAt: Int64, decode: (SyncRecord) throws -> SyncJSON?) throws -> Bool {
        let keys = Self.scope(scope)
        let staged: [Value] = [.int(Phase.staged.rawValue)] + keys
        let previous = try verified.map { try SyncHead(SyncJSON.parse($0)) }
        let visibleBase = try visible.map { try SyncHead(SyncJSON.parse($0)).base } ?? 0
        do {
            guard let candidate else { throw SyncProtocolError("missing_head") }
            let head = try SyncHead(SyncJSON.parse(candidate))
            try head.verifyCheckpoint(pin: pin, scope: scope, verified: previous, floor: floor)
            let changedBuckets = try db.all("""
                SELECT DISTINCT bucket FROM records WHERE phase=? AND collection=? AND owner=? AND dirty=2
                """, staged)
            var dirty = Set(changedBuckets.map { Int($0[0].int!) })
            if head.base > (previous?.base ?? 0) {
                let dropped = try db.all("""
                    SELECT DISTINCT bucket FROM records WHERE phase=? AND collection=? AND owner=? AND head<?
                    """, staged + [.int(head.base)])
                dirty.formUnion(dropped.map { Int($0[0].int!) })
            }
            let calculated = try digest(db, phase: .staged, scope: scope, dirty: dirty, base: head.base, save: false)
            try syncRequire(calculated.count == head.count, "count_mismatch")
            let tooNew = try db.all("""
                SELECT 1 FROM records WHERE phase=? AND collection=? AND owner=? AND head>? LIMIT 1
                """, staged + [.int(head.number)])
            try syncRequire(tooNew.isEmpty, "record_head")
            let generation = pin.latest?.collections[scope.collection]?.count ?? 0
            try calculated.verify(head)
            if scope.collection == "device" { try syncRequire(head.count <= 1, "device_record_count") }
            if scope.collection == "quota" { try syncRequire(head.count <= 1, "quota_record_count") }
            // The feed transaction can span many pages. Decode a bounded
            // batch into staged rows and roll all validation writes back on
            // error, including a key that only becomes unavailable midway.
            try db.run("SAVEPOINT decode_sync_delta")
            do {
                var decodedBytes = 0
                while true {
                    try Task.checkCancellation()
                    let changed = try db.all("""
                        SELECT body,bucket,key FROM records INDEXED BY staged_pending_digest
                        WHERE phase=? AND collection=? AND owner=? AND dirty=2 AND head>=?
                        LIMIT 8
                        """, staged + [.int(head.base)])
                    if changed.isEmpty { break }
                    for row in changed {
                        let record = try SyncRecord(SyncJSON.parse(row[0].bytes!))
                        try syncRequire(record.generation <= generation, "unknown_generation")
                        let payload = try decode(record)?.encoded()
                        decodedBytes += payload?.count ?? 0
                        if ["session", "transcript", "request", "quota"].contains(scope.collection) {
                            try syncRequire(decodedBytes <= 96 * 1024 * 1024, "collection_batch_size")
                        }
                        try db.run("""
                            UPDATE records SET payload=?,dirty=1
                            WHERE phase=? AND collection=? AND owner=? AND bucket=? AND key=?
                            """, [payload.map(Value.bytes) ?? .null] + staged + [row[1], row[2]])
                    }
                }
                try db.run("RELEASE decode_sync_delta")
            } catch {
                try db.run("ROLLBACK TO decode_sync_delta")
                try db.run("RELEASE decode_sync_delta")
                throw error
            }
            for i in dirty {
                try db.run("INSERT OR REPLACE INTO buckets VALUES (?,?,?,?,?,?)",
                           staged + [.int(Int64(i)), .bytes(calculated.hashes[i]), .int(Int64(calculated.counts[i]))])
            }
            if head.base > 0 {
                try db.run("DELETE FROM records WHERE phase=? AND collection=? AND owner=? AND head<?",
                           staged + [.int(head.base)])
            }
            try db.run("UPDATE streams SET verified=?,state=?,dirty=0 WHERE collection=? AND owner=?",
                       [.bytes(candidate), .text(head.complete ? "current" : "incomplete")] + keys)
            guard head.complete else {
                if visible != nil, let owner = pin.latest?.devices[scope.owner],
                   !owner.active, owner.last?[scope.collection] == head.checkpoint {
                    try clearVisibleStream(db, scope: scope)
                    return true
                }
                return false
            }
            if head.base > visibleBase {
                try db.run("DELETE FROM records WHERE phase=? AND collection=? AND owner=? AND head<?",
                           [.int(Phase.visible.rawValue)] + keys + [.int(head.base)])
            }
            try db.run("""
                INSERT OR REPLACE INTO records
                SELECT ?,collection,owner,bucket,key,head,generation,digest_entry,body,payload,0
                FROM records INDEXED BY staged_pending_visibility
                WHERE phase=? AND collection=? AND owner=? AND dirty=1
                """, [.int(Phase.visible.rawValue)] + staged)
            try db.run("""
                UPDATE records INDEXED BY staged_pending_visibility SET dirty=0
                WHERE phase=? AND collection=? AND owner=? AND dirty=1
                """, staged)
            try db.run("UPDATE streams SET visible=? WHERE collection=? AND owner=?", [.bytes(candidate)] + keys)
            if scope.collection == SyncCollection.quota, quotaReceiptAt > 0, candidate != visible {
                try recordQuotaReceipt(db, head: head, at: quotaReceiptAt)
            }
            return false
        } catch let error as SyncProtocolError {
            if error.code == "keys_unavailable" { return false }
            let conflict = ["head_rollback", "head_fork", "roster_fork"].contains(error.code)
            try db.run("UPDATE streams SET state=?,dirty=0 WHERE collection=? AND owner=?",
                       [.text(conflict ? "conflict" : "incomplete")] + keys)
            return false
        }
    }

    package func head(_ scope: SyncScope, phase: Phase) throws -> SyncHead? {
        let db = try db()
        let data: Data?
        if phase == .writer {
            data = try db.all("SELECT head FROM writers WHERE collection=?", [.text(scope.collection)]).first?.first?.bytes
        } else {
            let column = phase == .visible ? "visible" : "verified"
            data = try db.all("SELECT \(column) FROM streams WHERE collection=? AND owner=?", Self.scope(scope)).first?.first?.bytes
        }
        return try data.map { try SyncHead(SyncJSON.parse($0)) }
    }

    package func candidateHeads() throws -> [SyncHead] {
        try db().all("SELECT candidate FROM streams WHERE candidate IS NOT NULL").map {
            try SyncHead(SyncJSON.parse($0[0].bytes!))
        }
    }

    package func checkpoints(candidate: Bool = false) throws -> [String: [String: SyncCheckpoint]] {
        let column = candidate ? "candidate" : "verified"
        let db = try db()
        var result: [String: [String: SyncCheckpoint]] = [:]
        for row in try db.all("SELECT collection,owner,\(column) FROM streams WHERE \(column) IS NOT NULL") {
            let head = try SyncHead(SyncJSON.parse(row[2].bytes!))
            result[row[1].text!, default: [:]][row[0].text!] = head.checkpoint
        }
        return result
    }

    package func streamStates() throws -> [String: [String: String]] {
        var states: [String: [String: String]] = [:]
        for row in try db().all("SELECT collection,owner,state FROM streams WHERE state IS NOT NULL") {
            states[row[1].text!, default: [:]][row[0].text!] = row[2].text!
        }
        return states
    }

    package func writerHeads() throws -> [String: Int64] {
        var heads: [String: Int64] = [:]
        for row in try db().all("SELECT collection,head FROM writers") {
            heads[row[0].text!] = try SyncHead(SyncJSON.parse(row[1].bytes!)).number
        }
        return heads
    }

    /// `containing` narrows the scan to payloads holding those bytes, so one
    /// record can be found without decoding every body in the collection.
    package func visible(owner: String, collection: String, limit: Int = -1, maximumPayloadBytes: Int = Int.max,
                         containing: Data? = nil) throws -> [SyncJSON] {
        var sql = "SELECT payload FROM records WHERE phase=? AND collection=? AND owner=? AND payload IS NOT NULL AND LENGTH(payload)<=?"
        var values: [Value] = [.int(Phase.visible.rawValue), .text(collection), .text(owner), .int(Int64(maximumPayloadBytes))]
        if let containing {
            sql += " AND instr(payload, ?)>0"
            values.append(.bytes(containing))
        }
        return try db().all(sql + " LIMIT ?", values + [.int(Int64(limit))]).compactMap {
            guard let data = $0[0].bytes else { return nil }
            let value = try SyncJSON.parse(data)
            return value == .object([:]) ? nil : value
        }
    }

    /// A drain may receive a newer version before it can verify the previous
    /// staged version. The missing account list interrupts the trusted run.
    private static func noteSupersededQuotaVersion(_ db: SyncDatabase, record: SyncRecord, at: Int64) throws {
        let owner = Value.text(record.scope.owner)
        guard let overwritten = try db.all("""
            SELECT head FROM records WHERE phase=? AND collection=? AND owner=?
                AND bucket=? AND key=? AND dirty>0 AND head<?
            """, [.int(Phase.staged.rawValue)] + scope(record.scope)
                + [.int(Int64(record.bucket)), .bytes(record.key), .int(record.number)]).first?.first?.int
        else { return }
        try db.run("""
            INSERT INTO quota_receipt_gaps VALUES (?,?,?)
            ON CONFLICT(owner) DO UPDATE SET received=excluded.received
            """, [owner, .int(overwritten), .int(at)])
    }

    private static func recordQuotaReceipt(_ db: SyncDatabase, head: SyncHead, at: Int64) throws {
        let owner = Value.text(head.scope.owner)
        if let gap = try db.all("SELECT head,received FROM quota_receipt_gaps WHERE owner=?", [owner]).first,
           let number = gap[0].int, number < head.number {
            let empty = try SyncJSON.object([:]).encoded()
            try db.run("INSERT OR IGNORE INTO quota_receipts VALUES (?,?,?,?)",
                       [owner, .int(number), gap[1], .bytes(empty)])
            try db.run("DELETE FROM quota_receipt_gaps WHERE owner=?", [owner])
        }
        let previous = try db.all("""
            SELECT head,received,accounts FROM quota_receipts WHERE owner=? ORDER BY head DESC LIMIT 1
            """, [owner]).first
        guard head.number > (previous?[0].int ?? 0) else { return }
        let rows = try db.all("""
            SELECT payload FROM records WHERE phase=? AND collection=? AND owner=? AND payload IS NOT NULL
            """, [.int(Phase.visible.rawValue)] + scope(head.scope))
        let tags = try rows.count == 1 ? rows[0][0].bytes.flatMap {
            SyncQuotaReceipt.accountTags(try SyncJSON.parse($0))
        } : nil
        let accounts = try SyncJSON.object(Dictionary(uniqueKeysWithValues:
            (tags ?? [:]).map { (SyncJSONKey($0.key), .string($0.value)) })).encoded()
        // Consecutive versions with identical account lists are one run.
        // An unreadable or withdrawn version cuts the previous run.
        if accounts == previous?[2].bytes { return }
        let received = max(at, previous?[1].int ?? 0)
        try db.run("INSERT INTO quota_receipts VALUES (?,?,?,?)",
                   [owner, .int(head.number), .int(received), .bytes(accounts)])
        // Retain the last transition before the longest supported window.
        try db.run("""
            DELETE FROM quota_receipts WHERE owner=? AND head<(
                SELECT MAX(head) FROM quota_receipts WHERE owner=? AND received<?)
            """, [owner, owner, .int(received - 63_072_000)])
    }

    package func quotaReceipts(owners: Set<String>, matchingHeads: [String: Data]) throws
        -> (versions: [String: [SyncQuotaReceipt]], completeOwners: Set<String>) {
        let db = try db()
        let current = try db.all("""
            SELECT owner,visible FROM streams WHERE collection=? AND state='current' AND candidate=visible
            """, [.text(SyncCollection.quota)])
        let complete = Set(current.compactMap { row -> String? in
            guard let owner = row[0].text, owners.contains(owner), let head = row[1].bytes,
                  head == matchingHeads[owner] else { return nil }
            return owner
        })
        var result: [String: [SyncQuotaReceipt]] = [:]
        for owner in complete {
            result[owner] = try db.all("""
                SELECT received,accounts FROM quota_receipts WHERE owner=? ORDER BY head
                """, [.text(owner)]).map { row in
                    let tags = try SyncJSON.parse(row[1].bytes!).dictionary ?? [:]
                    return .init(receivedAt: row[0].int!, accounts: Dictionary(uniqueKeysWithValues:
                        tags.compactMap { key, value in value.text.map { (key.text, $0) } }))
                }
        }
        return (result, complete)
    }

    /// Where a paged read of visible records resumes: the last row's primary
    /// key within the owner's collection.
    /// Each owner's visible head of a collection, as stored: it changes in
    /// the same transaction as the owner's visible records, so two equal
    /// reads bracket a scan that saw one version of them.
    package func visibleHeads(collection: String) throws -> [String: Data] {
        let rows = try db().all("""
            SELECT owner,visible FROM streams WHERE collection=? AND visible IS NOT NULL
            """, [.text(collection)])
        return Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            guard let owner = row[0].text, let head = row[1].bytes else { return nil }
            return (owner, head)
        })
    }

    package struct VisibleCursor: Sendable, Equatable {
        package let bucket: Int64
        package let key: Data
    }

    package struct VisiblePage: Sendable {
        /// Payloads whose top-level `kind` is one of the kinds asked for.
        package let payloads: [SyncJSON]
        /// The publishing head for each payload, in the same order.
        package let headNumbers: [Int64]
        /// The next page's start, or nil when the scan reached the end.
        package let next: VisibleCursor?
    }

    /// One page of an owner's visible records of the given top-level kinds,
    /// in primary-key order, so a reader keeps memory flat however large the
    /// collection is.
    ///
    /// SQLite narrows the scan before any payload is parsed: a row longer
    /// than `maximumPayloadBytes` is skipped on its length (which SQLite reads
    /// from the record header, not the body), and a row is parsed only when
    /// its canonical bytes contain `"kind":"<kind>"` for one of `kinds`. That
    /// byte test can also match an object nested inside another record, so
    /// every parsed payload is checked again for its own top-level `kind`;
    /// the length bound is what keeps such a false match cheap. `limit` caps
    /// the rows SQLite returns, before that second check, so a page can come
    /// back short or empty while `next` still points further on.
    package func visiblePage(owner: String, collection: String, kinds: [String], maximumPayloadBytes: Int,
                             after: VisibleCursor?, limit: Int, containing: Data? = nil) throws -> VisiblePage {
        try Self.visiblePage(db(), owner: owner, collection: collection, kinds: kinds,
                             maximumPayloadBytes: maximumPayloadBytes, after: after, limit: limit, containing: containing)
    }

    package static func visiblePage(_ db: SyncDatabase, owner: String, collection: String, kinds: [String],
                                    maximumPayloadBytes: Int, after: VisibleCursor?, limit: Int,
                                    containing: Data? = nil) throws -> VisiblePage {
        precondition(!kinds.isEmpty && limit > 0, "a paged read names its kinds and a positive page size")
        var sql = """
            SELECT bucket,key,payload,head FROM records
            WHERE phase=? AND collection=? AND owner=? AND payload IS NOT NULL AND LENGTH(payload)<=?
            """
        var values: [Value] = [.int(Phase.visible.rawValue), .text(collection), .text(owner), .int(Int64(maximumPayloadBytes))]
        sql += " AND (" + kinds.map { _ in "instr(payload, ?)>0" }.joined(separator: " OR ") + ")"
        values += try kinds.map { kind in
            var needle = Data("\"kind\":".utf8)
            needle.append(try SyncJSON.string(kind).encoded())
            return .bytes(needle)
        }
        if let containing {
            sql += " AND instr(payload, ?)>0"
            values.append(.bytes(containing))
        }
        if let after {
            sql += " AND (bucket,key)>(?,?)"
            values += [.int(after.bucket), .bytes(after.key)]
        }
        let rows = try db.all(sql + " ORDER BY bucket,key LIMIT ?", values + [.int(Int64(limit))])
        var payloads: [SyncJSON] = []
        var headNumbers: [Int64] = []
        for row in rows {
            guard let data = row[2].bytes, let head = row[3].int else { continue }
            let value = try SyncJSON.parse(data)
            guard let kind = value["kind"]?.text, kinds.contains(kind) else { continue }
            payloads.append(value)
            headNumbers.append(head)
        }
        let next = rows.count == limit ? rows.last.flatMap { row -> VisibleCursor? in
            guard let bucket = row[0].int, let key = row[1].bytes else { return nil }
            return VisibleCursor(bucket: bucket, key: key)
        } : nil
        return VisiblePage(payloads: payloads, headNumbers: headNumbers, next: next)
    }

    private static func consentControlSubject(_ bytes: Data) -> String? {
        guard let wire = try? SyncJSON.parse(bytes),
              wire["kind"] == .string(SyncUsageSummary.Kind.consent.rawValue) ||
              (wire["kind"] == .string(SyncUsageSummary.Kind.subject.rawValue) && wire["revision"] == .int(1)),
              let subject = wire["subject"]?.text, subject.hasPrefix("s-"), UsageSummaryInput.isSubjectID(subject) else { return nil }
        return subject
    }

    private static func collectVisibleConsentSubjects(_ db: SyncDatabase, owner: String,
                                                      into subjects: inout Set<String>) throws {
        var cursor: VisibleCursor?
        repeat {
            try Task.checkCancellation()
            let page = try visiblePage(db, owner: owner, collection: SyncCollection.usageSummary,
                                       kinds: [SyncUsageSummary.Kind.consent.rawValue],
                                       maximumPayloadBytes: SyncCollection.usageDayPayloadLimit, after: cursor, limit: 32)
            for payload in page.payloads {
                if let consent = try? SyncUsageSummary.Consent(payload, owner: owner) {
                    subjects.insert(consent.subject)
                }
            }
            cursor = page.next
        } while cursor != nil
    }

    private static func latchVerifiedUsageWithdrawals(_ db: SyncDatabase, roster: SyncRoster, device: String,
                                                      subjects: Set<String>) throws {
        guard !subjects.isEmpty else { return }
        var full = Set<String>()
        for member in roster.devices.values where member.kind == .full {
            if member.active {
                full.insert(member.id)
            } else if let final = member.last?[SyncCollection.usageSummary],
                      let visible = try db.all("SELECT visible FROM streams WHERE collection=? AND owner=?",
                          [.text(SyncCollection.usageSummary), .text(member.id)]).first?.first?.bytes,
                      try SyncHead(SyncJSON.parse(visible)).checkpoint == final {
                full.insert(member.id)
            }
        }
        for subject in subjects.sorted() {
            let rows = try db.all("""
                SELECT owner,payload FROM records WHERE phase=? AND collection=? AND payload IS NOT NULL
                    AND instr(payload,?)>0 AND (instr(payload,'usage_summary_consent')>0 OR instr(payload,'usage_summary_subject')>0)
                """, [.int(Phase.visible.rawValue), .text(SyncCollection.usageSummary), .text(subject)])
            var roots: [UsageSummaryInput.SubjectRevision] = []
            var records: [SyncUsageSummary.Consent] = []
            for row in rows {
                guard let owner = row[0].text, full.contains(owner),
                      let bytes = row[1].bytes, let wire = try? SyncJSON.parse(bytes),
                      wire["subject"] == .string(subject) else { continue }
                if let consent = try? SyncUsageSummary.Consent(wire, owner: owner) {
                    records.append(consent)
                } else if let revision = UsageSummaryInput.subjectRevision(wire, owner: owner),
                          revision.revision == 1, revision.origin == "legacy", revision.importer == owner {
                    roots.append(revision)
                }
            }
            for root in roots {
                let grant = SyncUsageSummary.resolveGrant(root: root, records: records, fullOwners: full, closed: [])
                let generations = grant.previousGenerations.union([grant.generation])
                for consent in records where consent.root == root.digest && consent.action == "withdraw" &&
                    generations.contains(consent.grant) {
                    try latchUsageGrant(db, workspace: roster.workspace, device: device, consent: consent, intent: nil)
                }
            }
        }
    }

    package func closedUsageGrants(workspace: String) throws -> Set<String> {
        let ledger = try metadata("usage_consent_ledger")
        guard ledger?["workspace"] == .string(workspace),
              ledger?["device"] == (try metadata("configuration"))?["device"] else { return [] }
        return Set(ledger?["grants"]?.dictionary?.values.compactMap { $0["grant"]?.text } ?? [])
    }

    package func localUsageGrantIntents(workspace: String, device: String) throws -> [SyncJSON] {
        let ledger = try metadata("usage_consent_ledger")
        guard ledger?["workspace"] == .string(workspace), ledger?["device"] == .string(device) else { return [] }
        return (ledger?["grants"]?.dictionary ?? [:]).sorted { $0.key.text < $1.key.text }.compactMap { _, row in
            row["operation"]?.text != nil ? row : nil
        }
    }

    private static func latchUsageGrant(_ db: SyncDatabase, workspace: String, device: String,
                                        consent: SyncUsageSummary.Consent, intent: String?) throws {
        var ledger = try metadata(db, "usage_consent_ledger") ?? .object([:])
        if ledger["workspace"] != .string(workspace) || ledger["device"] != .string(device) {
            ledger = .object(["workspace": .string(workspace), "device": .string(device)])
        }
        let grants = ledger["grants"] ?? .object([:])
        let tuple = "\(consent.subject)/\(consent.root)/\(consent.grant)"
        let key = SyncJSONKey(tuple)
        let row: SyncJSON = .object(["subject": .string(consent.subject), "root": .string(consent.root),
            "grant": .string(consent.grant), "operation": intent.map(SyncJSON.string) ?? .null])
        if intent == nil || grants[tuple] == nil {
            try setMetadata(db, "usage_consent_ledger", ledger.setting("grants", grants.setting(key, row)))
        }
    }

    package func latchLocalUsageWithdrawal(workspace: String, device: String, wire: SyncJSON, operation: String) throws {
        let db = try db()
        let config = try Self.metadata(db, "configuration")
        try syncRequire(config?["workspace"] == .string(workspace) && config?["device"] == .string(device), "usage_decision_changed")
        let consent = try SyncUsageSummary.Consent(wire, owner: device)
        try syncRequire(consent.action == "withdraw", "usage_decision_withdrawal")
        try db.transaction { try Self.latchUsageGrant(db, workspace: workspace, device: device, consent: consent, intent: operation) }
    }

    package func lastAcceptedUsageSummary() throws -> SyncUsageSummary.PublishedResult? {
        guard exists() else { return nil }
        let db = try db()
        guard let workspace = try Self.metadata(db, "configuration")?["workspace"]?.text,
              try Self.metadata(db, "usage_summary_adopted")?.text == workspace else { return nil }
        return try acceptedUsageSummary(workspace: workspace)
    }

    package func acceptedUsageSummary(workspace: String) throws -> SyncUsageSummary.PublishedResult? {
        let db = try db()
        guard let bytes = try db.all("SELECT body FROM usage_summary_accepted WHERE workspace=?", [.text(workspace)])
            .first?.first?.bytes else {
            acceptedUsage = nil
            return nil
        }
        // One read of the totals asks for this several times, and decoding
        // checks a digest over every day. The row is still read each time, so
        // a write from any connection is seen; only equal bytes are reused.
        if let acceptedUsage, acceptedUsage.body == bytes { return acceptedUsage.result }
        let result = try SyncUsageSummary.PublishedResult(SyncJSON.parse(bytes))
        acceptedUsage = (bytes, result)
        return result
    }

    package func usageAdoptionPins(workspace: String) throws -> [SyncUsageSummary.AdoptionPin] {
        let pins = try metadata("usage_summary_pins")
        guard pins?["workspace"] == .string(workspace),
              pins?["device"] == (try metadata("configuration"))?["device"] else { return [] }
        return try (pins?["pins"]?.items ?? []).map(SyncUsageSummary.AdoptionPin.init)
    }

    package func usageAdoptionRecoveryRequired(workspace: String, result: SyncUsageSummary.PublishedResult?) throws -> Bool {
        guard result == nil else { return false }
        return try metadata("usage_summary_adopted") == .string(workspace) || !usageAdoptionPins(workspace: workspace).isEmpty
    }

    package func matchesUsageAdoption(mark: UsageSummaryReadMark, workspace: String, previous: String?,
                                      priorPins: [SyncJSON]?, closedGrants: Set<String>?) throws -> Bool {
        guard try usageSummaryReadMark(includeDevice: true) == mark,
              try metadata("configuration")?["workspace"] == .string(workspace),
              try acceptedUsageSummary(workspace: workspace)?.manifest.digest == previous else { return false }
        if let priorPins, try usageAdoptionPins(workspace: workspace).map(\.wire) != priorPins { return false }
        if let closedGrants, try closedUsageGrants(workspace: workspace) != closedGrants { return false }
        return true
    }

    package func acceptUsageSummary(_ result: SyncUsageSummary.PublishedResult, mark: UsageSummaryReadMark,
                                    workspace: String, previous: String?, continuity: [SyncUsageSummary.AdoptionPin]? = nil,
                                    priorPins: [SyncJSON]? = nil, closedGrants: Set<String>? = nil) throws -> Bool {
        let db = try db()
        // No suspension between final verification and the transaction. A
        // concurrent viewer cannot overwrite a newer accepted watermark.
        guard try matchesUsageAdoption(mark: mark, workspace: workspace, previous: previous,
                                       priorPins: priorPins, closedGrants: closedGrants) else { return false }
        try db.transaction {
            try db.run("INSERT OR REPLACE INTO usage_summary_accepted VALUES (?,?)",
                       [.text(workspace), .bytes(result.payload.encoded())])
            try Self.setMetadata(db, "usage_summary_adopted", .string(workspace))
            if let continuity {
                let device = try Self.metadata(db, "configuration")?["device"] ?? .null
                try Self.setMetadata(db, "usage_summary_pins", .object([
                    "workspace": .string(workspace), "device": device, "pins": .array(continuity.map(\.wire))
                ]))
            }
        }
        return true
    }

    package struct UsageSummaryReadMark: Equatable, Sendable, Codable {
        package let roster: Data?
        // An upgrade can fill payloads at the same signed head.
        let payloadReader: String?
        package let summary: [String: Data]
        package let usage: [String: Data]
        package let device: [String: Data]
        package let summaryStates: [String: String]
        package let usageStates: [String: String]
        package let pendingUsageOwners: [String]
        package let visibleSummary: [String: Data]
        package let visibleUsage: [String: Data]
        package let visibleDevice: [String: Data]

        package func matchesUsageAuthority(_ other: Self) -> Bool {
            roster == other.roster && payloadReader == other.payloadReader &&
                summary == other.summary && visibleSummary == other.visibleSummary &&
                summaryStates == other.summaryStates
        }

        // A new manifest advances the publisher's signed summary head.
        // The caller must also prove the same term and resolved controls.
        package func matchesExceptPublisher(_ other: Self, publisher: String) -> Bool {
            guard roster == other.roster, payloadReader == other.payloadReader,
                  summaryStates == other.summaryStates,
                  summary[publisher] != nil, other.summary[publisher] != nil,
                  summary[publisher] == visibleSummary[publisher],
                  other.summary[publisher] == other.visibleSummary[publisher] else { return false }
            return summary.filter { $0.key != publisher } == other.summary.filter { $0.key != publisher }
                && visibleSummary.filter { $0.key != publisher } == other.visibleSummary.filter { $0.key != publisher }
        }

        package func matchesUsageControls(_ other: Self) -> Bool {
            matchesUsageAuthority(other) && usage == other.usage && visibleUsage == other.visibleUsage &&
                usageStates == other.usageStates && pendingUsageOwners == other.pendingUsageOwners
        }
    }

    package func usageSummaryReadMark(includeDevice: Bool = false) throws -> UsageSummaryReadMark {
        let db = try db()
        func heads(_ collection: String) throws -> [String: Data] {
            try Dictionary(uniqueKeysWithValues: db.all("""
                SELECT owner,verified FROM streams WHERE collection=? AND verified IS NOT NULL
                """, [.text(collection)]).compactMap { row in
                    guard let owner = row[0].text, let bytes = row[1].bytes else { return nil }
                    return (owner, bytes)
                })
        }
        return try UsageSummaryReadMark(
            roster: db.all("SELECT body FROM rosters ORDER BY version DESC LIMIT 1").first?.first?.bytes,
            payloadReader: Self.metadata(db, "payload_reader")?.text,
            summary: heads(SyncCollection.usageSummary), usage: heads(SyncCollection.usage), device: includeDevice ? heads("device") : [:],
            summaryStates: streamStates().compactMapValues { $0[SyncCollection.usageSummary] },
            usageStates: streamStates().compactMapValues { $0[SyncCollection.usage] },
            pendingUsageOwners: db.all("""
                SELECT owner FROM streams WHERE collection=? AND dirty=1 ORDER BY owner
                """, [.text(SyncCollection.usage)]).compactMap { $0[0].text },
            visibleSummary: visibleHeads(collection: SyncCollection.usageSummary),
            visibleUsage: visibleHeads(collection: SyncCollection.usage), visibleDevice: includeDevice ? visibleHeads(collection: "device") : [:]
        )
    }

    package func libraryState(_ key: String) throws -> Data? {
        try db().all("SELECT bytes FROM library_state WHERE key=?", [.text(key)]).first?.first?.bytes
    }

    package func writeLibraryState(_ bytes: Data, key: String) throws {
        try db().run("INSERT OR REPLACE INTO library_state VALUES (?,?)", [.text(key), .bytes(bytes)])
    }

    package func libraryVisibleRows(owner: String) throws -> [(Data?, Data)] {
        try db().all("""
            SELECT payload, CASE WHEN payload IS NULL THEN body ELSE X'' END
            FROM records WHERE phase=? AND collection=? AND owner=?
            """, [.int(Phase.visible.rawValue), .text(SyncCollection.library), .text(owner)]).compactMap {
            guard let body = $0[1].bytes else { return nil }
            return ($0[0].bytes, body)
        }
    }

    package func libraryWriterBodies(owner: String) throws -> [SyncRecord] {
        try db().all("SELECT body FROM records WHERE phase=? AND collection=? AND owner=?",
                     [.int(Phase.writer.rawValue), .text(SyncCollection.library), .text(owner)]).compactMap {
            guard let data = $0[0].bytes else { return nil }
            let record = try SyncRecord(SyncJSON.parse(data))
            return record.deleted ? nil : record
        }
    }

    package func proposedDigest(scope: SyncScope, records: [SyncRecord], reset: Bool) throws -> SyncBucketDigest {
        try Self.digest(db(), phase: .writer, scope: scope, dirty: Set(records.map(\.bucket)),
                        replacing: records, reset: reset, save: false)
    }

    package func writerRecords(collection: String, owner: String) throws -> [SyncRecord] {
        try db().all("""
            SELECT body FROM records WHERE phase=? AND collection=? AND owner=?
            """, [.int(Phase.writer.rawValue), .text(collection), .text(owner)]).compactMap {
            guard let bytes = $0[0].bytes else { return nil }
            return try SyncRecord(SyncJSON.parse(bytes))
        }
    }

    package func pending(_ collection: String? = nil) throws -> [Pending] {
        let db = try db()
        let rows = try collection.map {
            try db.all("SELECT collection,body,plaintext FROM outbox WHERE collection=?", [.text($0)])
        } ?? db.all("SELECT collection,body,plaintext FROM outbox ORDER BY collection")
        return rows.map { Pending(collection: $0[0].text!, body: $0[1].bytes!, plaintext: $0[2].bytes!) }
    }

    func armQuotaWithdrawal() throws {
        let db = try db()
        if try Self.metadata(db, SyncQuotaPublication.intentKey) == nil {
            try Self.setMetadata(db, SyncQuotaPublication.intentKey, .string("armed"))
        }
    }

    func updateQuotaPending(_ pending: Pending, plaintext: SyncJSON) throws {
        let db = try db()
        try syncRequire(Self.contains(db, pending: pending), "quota_pending_changed")
        try updatePending(pending, plaintext: plaintext.encoded())
    }

    func markQuotaTransportAttempt(_ pending: Pending) throws -> Pending {
        let work = try SyncJSON.parse(pending.plaintext).setting("transport_attempted", .bool(true))
        try updateQuotaPending(pending, plaintext: work)
        return try Pending(collection: pending.collection, body: pending.body, plaintext: work.encoded())
    }

    func replaceUnattemptedQuota(_ pending: Pending, with replacement: Pending) throws {
        let db = try db()
        try db.transaction {
            guard let stored = try self.pending(pending.collection).first,
                  stored.body == pending.body,
                  try SyncJSON.parse(stored.plaintext)["transport_attempted"] == .bool(false)
            else { throw SyncProtocolError("quota_pending_changed") }
            let previous = try SyncJSON.parse(stored.body)["head"]
            let next = try SyncJSON.parse(replacement.body)["head"]
            try syncRequire(previous?["head"] == next?["head"] && previous?["previous"] == next?["previous"],
                            "quota_pending_head")
            try save(replacement)
        }
    }

    package func save(_ pending: Pending) throws {
        try db().run("INSERT OR REPLACE INTO outbox VALUES (?,?,?)",
                     [.text(pending.collection), .bytes(pending.body), .bytes(pending.plaintext)])
    }

    func saveUsagePublicationEnvelope(_ pending: Pending, key: UsagePublicationKey,
                                      mark: UsageSummaryReadMark) throws {
        let runKey = UsageProjectorRunKey(workspace: key.workspace, device: key.device, claimDigest: key.claimDigest)
        let scope = SyncScope(workspace: key.workspace, collection: SyncCollection.usageSummary, owner: key.device)
        let db = try db()
        try db.transaction {
            try syncRequire(usageSummaryReadMark() == mark, "usage_projector_evidence_changed")
            guard let progress = try usagePublicationProgress(for: runKey),
                  let link = try PublicationEnvelope(SyncJSON.parse(pending.plaintext), scope: scope),
                  progress.run.plan == key, link.key == key, progress.run.invalidationReason == nil,
                  try usagePublicationStorageStop(for: key) == nil else {
                throw UsagePublicationJournalError.invalidTransition
            }
            try requireUsagePublicationSendEvidence(progress.header)
            let expectedIndex = link.operation == .manifest ? progress.header.batches.count : progress.receivedRecords
            guard progress.run.phase == (link.operation == .manifest ? .manifestPending : .writingRecords),
                  link.projection.batchIndex == expectedIndex,
                  try usagePublicationReceipt(for: key, batch: expectedIndex) == nil else {
                throw UsagePublicationJournalError.invalidTransition
            }
            try db.run("INSERT INTO outbox VALUES (?,?,?)",
                       [.text(pending.collection), .bytes(pending.body), .bytes(pending.plaintext)])
        }
    }

    func requireUsagePublicationSendEvidence(_ header: UsagePublicationPlan.Header) throws {
        try syncRequire(acceptedUsageSummary(workspace: header.key.workspace)?.manifest.digest ==
            header.evidence.referenceManifestDigest && closedUsageGrants(workspace: header.key.workspace)
                .isDisjoint(with: header.evidence.consentGenerations.values), "usage_projector_evidence_changed")
    }

    /// Repair a writer that fell behind while its outbox envelope was
    /// displaced. Restore the full encrypted collection, including controls.
    func restoreUsagePublicationWriter(for key: UsagePublicationKey, mark: UsageSummaryReadMark) throws {
        let scope = SyncScope(workspace: key.workspace, collection: SyncCollection.usageSummary, owner: key.device)
        let db = try db()
        try db.transaction {
            let writer = try head(scope, phase: .writer)
            let verified = try head(scope, phase: .staged)
            let visible = try head(scope, phase: .visible)
            if writer?.checkpoint == verified?.checkpoint { return }
            let keys = Self.scope(scope)
            guard try usageSummaryReadMark() == mark, let verified, verified.checkpoint == visible?.checkpoint,
                  verified.complete, verified.number > (writer?.number ?? 0),
                  mark.summaryStates[key.device] == "current",
                  try db.all("SELECT dirty FROM streams WHERE collection=? AND owner=?", keys).first?.first?.int == 0,
                  try pending(scope.collection).isEmpty else {
                throw SyncProtocolError("usage_publication_writer_unverified")
            }
            let prefix: [Value] = [.int(Phase.writer.rawValue)] + keys
            try db.run("DELETE FROM records WHERE phase=? AND collection=? AND owner=?", prefix)
            try db.run("DELETE FROM buckets WHERE phase=? AND collection=? AND owner=?", prefix)
            try db.run("""
                INSERT INTO records
                SELECT ?,collection,owner,bucket,key,head,generation,digest_entry,body,NULL,0 FROM records
                WHERE phase=? AND collection=? AND owner=?
                """, [.int(Phase.writer.rawValue), .int(Phase.visible.rawValue)] + keys)
            let buckets = try db.all("SELECT DISTINCT bucket FROM records WHERE phase=? AND collection=? AND owner=?", prefix)
            let digest = try Self.digest(db, phase: .writer, scope: scope, dirty: Set(buckets.compactMap { $0[0].int.map(Int.init) }))
            try digest.verify(verified)
            try db.run("INSERT OR REPLACE INTO writers VALUES (?,?)", [.text(scope.collection), .bytes(verified.wire.encoded())])
        }
    }

    func verifiedUsagePublicationMirror(for key: UsagePublicationKey, mark: UsageSummaryReadMark)
        throws -> UsagePublicationOwnerMirror? {
        try Task.checkCancellation()
        let collection = SyncCollection.usageSummary
        guard try usageSummaryReadMark() == mark, mark.summary[key.device] == mark.visibleSummary[key.device],
              !["incomplete", "conflict"].contains(mark.summaryStates[key.device] ?? "") else { return nil }
        let head = try mark.visibleSummary[key.device].map { try SyncHead(SyncJSON.parse($0)) }
        guard head?.complete != false else { return nil }
        let db = try db()
        // Nondeleted unreadable records can conceal day or state IDs.
        var unreadable = false
        try db.rows("""
            SELECT body FROM records WHERE phase=? AND collection=? AND owner=? AND payload IS NULL
            """, [.int(Phase.visible.rawValue), .text(collection), .text(key.device)]) { row in
            if let body = row[0].bytes, try SyncRecord(SyncJSON.parse(body)).deleted { return }
            unreadable = true
        }
        guard !unreadable else { return nil }
        var records: [UsagePublicationMirrorEntry] = []
        var cursor: VisibleCursor?
        repeat {
            try Task.checkCancellation()
            let page = try Self.visiblePage(db, owner: key.device, collection: collection,
                kinds: ["usage_summary_day", "usage_summary_state"], maximumPayloadBytes: SyncCollection.usageDayPayloadLimit,
                after: cursor, limit: 32)
            for (wire, number) in zip(page.payloads, page.headNumbers) {
                let record = try UsagePublicationRecord(wire)
                records.append(.init(id: record.id, digest: record.digest, head: number))
            }
            cursor = page.next
        } while cursor != nil
        guard Set(records.map(\.id)).count == records.count else { throw UsagePublicationRecovery.damagedJournal }
        return .init(verifiedHead: head?.number ?? 0, verifiedHash: head?.checkpoint.hash,
                     records: records.sorted { SyncUsageSummary.less($0.id, $1.id) })
    }

    package func recordUsageSummaryDrain(roster: SyncRoster) throws {
        lastUsageSummaryDrain = (roster.hash, try cursor())
    }

    package func clearUsageSummaryDrain() {
        lastUsageSummaryDrain = nil
    }

    package func usageSummaryDrainExhausted(roster: SyncRoster, mark: UsageSummaryReadMark, includeDevice: Bool = false) throws -> Bool? {
        guard try usageSummaryReadMark(includeDevice: includeDevice) == mark else { return nil }
        let cursor = try self.cursor()
        return lastUsageSummaryDrain?.roster == roster.hash && lastUsageSummaryDrain?.cursor == cursor
    }

    /// D validates its persisted plan through this hook. Reconciliation
    /// always runs first and does not depend on the plan remaining eligible.
    package func validatePersistedUsageProjection(_ evidence: SyncJSON) throws -> Bool? {
        try extras.projectionReplay(self, evidence)
    }

    package func validatePersistedClaim(_ evidence: SyncJSON) throws -> Bool {
        try extras.claimReplay(self, evidence)
    }

    package func withUsageEvidence<T: Sendable>(_ body: @Sendable (isolated SyncStore) throws -> T) rethrows -> T {
        try body(self)
    }

    package enum PendingRefusal: Sendable {
        case definite
        case quotaStorage
        case storage(SyncHead)
        case displaced(SyncHead)
        case retiredLegacy(SyncHead)
    }

    package func discardRefused(_ pending: Pending, reason: PendingRefusal = .definite) throws {
        let db = try db()
        try db.transaction {
            guard try Self.contains(db, pending: pending) else { return }
            switch reason {
            case .definite: break
            case let .retiredLegacy(head):
                try rememberRetiredLegacy(pending, head: head, in: db)
            case .quotaStorage:
                let change = try SyncJSON.parse(pending.plaintext)["changes"]?.items?.first
                if let payload = change?["payload"], change?["deleted"] != .bool(true) {
                    let smaller = SyncQuotaFitting.stripShares(payload)
                    try Self.setMetadata(db, SyncQuotaPublication.candidateKey, smaller == payload ? .null : smaller)
                }
            case let .storage(head):
                if let plan = try PublicationEnvelope(SyncJSON.parse(pending.plaintext), scope: head.scope) {
                    try Self.recordUsagePublicationStorageStop(.init(plan: plan.key,
                        batchIndex: Int(plan.projection.batchIndex), operation: plan.operation,
                        refusedHead: head.number, reason: "storage_pressure"), in: db)
                }
            case let .displaced(head):
                if let plan = try PublicationEnvelope(SyncJSON.parse(pending.plaintext), scope: head.scope) {
                    try Self.invalidatePublication(plan.key, reason: "displaced", in: db)
                }
            }
            try Self.clear(db, pending: pending)
        }
    }

    // Keep only the signed checkpoint, record names and the repair descriptor.
    // A later verified feed supplies the bytes, never the retired outbox.
    private func rememberRetiredLegacy(_ pending: Pending, head: SyncHead, in db: SyncDatabase) throws {
        let work = try SyncJSON.parse(pending.plaintext)
        let records = try SyncJSON.parse(pending.body)["records"]?.items ?? []
        let changes = work["changes"]?.items ?? []
        try syncRequire(records.count == changes.count, "legacy_scope")
        var ids: [SyncJSONKey: SyncJSON] = [:]
        for (record, change) in zip(records, changes) {
            guard let key = record["key"]?.text, let id = change["id"]?.text,
                  DeviceSyncEngine.legacyUsageSubject(id) != nil else { throw SyncProtocolError("legacy_scope") }
            ids[SyncJSONKey(key)] = .string(id)
        }
        var entry = SyncJSON.object(["ids": .object(ids)])
        if try hasLegacyUsageJournal(),
           let raw = try db.all("SELECT body FROM usage_legacy_journal_plan WHERE id=1").first?.first?.bytes {
            let repair = try SyncJSON.parse(raw).setting("chunks", .array([]))
                .setting("restoring_visible", .bool(true)).setting("paused_locally", nil).setting("parked", nil)
            entry = entry.setting("repair", repair)
        }
        let prior = try Self.metadata(db, "usage_retired_heads") ?? .object([:])
        try Self.setMetadata(db, "usage_retired_heads", prior.setting(SyncJSONKey(head.checkpoint.hash), entry))
    }

    func retiredLegacy(_ head: SyncHead) throws -> Bool {
        try metadata("usage_retired_heads")?[head.checkpoint.hash] != nil
    }

    func adoptRetiredLegacy(_ head: SyncHead, displacing pending: Pending, at now: Int64) throws {
        let db = try db()
        guard let entry = try metadata("usage_retired_heads")?[head.checkpoint.hash],
              try self.head(head.scope, phase: .staged)?.checkpoint == head.checkpoint,
              let ids = entry["ids"]?.dictionary, try Self.contains(db, pending: pending)
        else { throw SyncProtocolError("legacy_outcome_pending") }
        var records: [SyncRecord] = []
        var changes: [SyncMutation] = []
        try db.rows("SELECT body,payload FROM records WHERE phase=? AND collection=? AND owner=? AND head=?",
                    [.int(Phase.staged.rawValue)] + Self.scope(head.scope) + [.int(head.number)]) { row in
            let record = try SyncRecord(SyncJSON.parse(row[0].bytes!))
            guard let id = ids[SyncJSONKey(SyncCrypto.b64(record.key))]?.text else { throw SyncProtocolError("legacy_scope") }
            let payload = try row[1].bytes.map(SyncJSON.parse)
            try syncRequire(record.deleted ? payload == nil : payload?["id"] == .string(id), "legacy_scope")
            records.append(record)
            changes.append(.init(identifier: id, payload: payload))
        }
        try syncRequire(records.count == ids.count, "legacy_scope")
        let work = DeviceSyncEngine.plaintext(changes, reset: false, complete: head.complete)
        let replacement = try Pending(collection: pending.collection, body: pending.body, plaintext: work.encoded())
        try acknowledge(replacement, head: head, records: records, at: now, repair: entry["repair"])
    }

    func invalidateUsagePublicationRetry(_ pending: Pending, link: PublicationEnvelope) throws {
        let db = try db()
        try db.transaction {
            guard let stored = try self.pending(pending.collection).first, stored.body == pending.body else { return }
            let work = try SyncJSON.parse(stored.plaintext)
            try Self.invalidatePublication(link.key, reason: "retry_invalidated", in: db)
            if work["transport_attempted"] == .bool(true) {
                try updatePending(stored, plaintext: work.setting("retry_invalidated", .bool(true)).encoded())
            } else {
                try Self.clear(db, pending: stored)
            }
        }
    }

    func discardUnattemptedRetiredPublication(_ envelope: Pending, scope: SyncScope) throws -> Bool {
        let db = try db()
        return try db.transaction {
            guard let stored = try pending(envelope.collection).first, stored.body == envelope.body else { return true }
            let work = try SyncJSON.parse(stored.plaintext)
            guard work["transport_attempted"] != .bool(true),
                  let link = try PublicationEnvelope(work, scope: scope),
                  try publicationOwner(link.key, current: nil) == .retiredPlan else { return false }
            try Self.clear(db, pending: stored)
            return true
        }
    }

    private static func contains(_ db: SyncDatabase, pending: Pending) throws -> Bool {
        try !db.all("SELECT 1 FROM outbox WHERE collection=? AND body=?",
                    [.text(pending.collection), .bytes(pending.body)]).isEmpty
    }

    private static func clear(_ db: SyncDatabase, pending: Pending) throws {
        try db.run("DELETE FROM outbox WHERE collection=? AND body=?",
                   [.text(pending.collection), .bytes(pending.body)])
    }

    package func publishedUsage(now: Int64) throws -> [String: SyncUsageReceipt] {
        let db = try db()
        try db.run("DELETE FROM usage_published WHERE length(digest)=0 AND acknowledged_at<=?", [.int(now - 300)])
        return try Dictionary(uniqueKeysWithValues: db.all(
            "SELECT id,digest,acknowledged_at FROM usage_published"
        ).map { row in
            guard let id = row[0].text, let digest = row[1].bytes, let at = row[2].int else {
                throw SyncProtocolError("usage_receipt")
            }
            return (id, SyncUsageReceipt(digest: digest, acknowledgedAt: at))
        })
    }

    package func usageArchivePart(id: String, key: Data, owner: String) throws -> (SyncRecord, SyncJSON)? {
        let db = try db()
        guard let bytes = try db.all("""
                  SELECT body FROM records WHERE phase=? AND collection='usage' AND owner=? AND bucket=? AND key=?
                  """, [.int(Phase.writer.rawValue), .text(owner), .int(Int64(key.first ?? 0)), .bytes(key)]).first?.first?.bytes
        else { return nil }
        let projects = try db.all("SELECT body FROM usage_published_projects WHERE id=?", [.text(id)]).first?.first?.bytes
        return try (SyncRecord(SyncJSON.parse(bytes)), projects.map(SyncJSON.parse) ?? .object([:]))
    }

    package func updateLocalUsageProjects(_ changes: [SyncMutation], rules: String?) throws {
        let db = try db()
        try db.transaction {
            for change in changes {
                try Self.writeProjects(db, id: change.identifier, projects: change.originalProjects)
            }
            if let rules { try Self.setMetadata(db, "usage_project_rules", .string(rules)) }
        }
    }

    private static func writeProjects(_ db: SyncDatabase, id: String, projects: SyncJSON?) throws {
        if let projects, projects.dictionary?.isEmpty == false {
            try db.run("""
                INSERT INTO usage_published_projects VALUES (?,?) ON CONFLICT(id) DO UPDATE SET body=excluded.body
                WHERE usage_published_projects.body<>excluded.body
                """, [.text(id), .bytes(projects.encoded())])
        } else {
            try db.run("DELETE FROM usage_published_projects WHERE id=?", [.text(id)])
        }
    }

    private static let receiptedUsageKinds: Set<String> = SyncUsageSummary.legacyKinds.union([
        "usage_hour", "usage_legacy", "usage_coverage", SyncCostAuthority.kind, SyncCostAuthority.coverageKind,
        SyncTokenAuthority.kind, SyncTokenAuthority.coverageKind
    ])

    package func acknowledge(_ pending: Pending, head: SyncHead, records: [SyncRecord], at: Int64 = 0, repair: SyncJSON? = nil) throws {
        let db = try db()
        try db.transaction {
            if pending.collection == SyncCollection.usageSummary {
                if let plan = try PublicationEnvelope(SyncJSON.parse(pending.plaintext), scope: head.scope) {
                    guard try Self.contains(db, pending: pending) else { return }
                    try Self.recordUsagePublicationReceipt(.init(plan: plan.key,
                        batchIndex: Int(plan.projection.batchIndex), operation: plan.operation,
                        targetManifestDigest: plan.projection.targetManifestDigest,
                        confirmedHead: head.number, confirmedHash: head.checkpoint.hash), in: db)
                }
                if let writer = try self.head(head.scope, phase: .writer), writer.number >= head.number {
                    try syncRequire(writer.number > head.number || writer.checkpoint == head.checkpoint, "usage_writer_conflict")
                    try Self.clear(db, pending: pending)
                    try Self.recordPublication(db, collection: pending.collection, at: at)
                    return
                }
            }
            let prefix: [Value] = [.int(Phase.writer.rawValue)] + Self.scope(head.scope)
            if head.base == head.number {
                try db.run("DELETE FROM records WHERE phase=? AND collection=? AND owner=?", prefix)
                try db.run("DELETE FROM buckets WHERE phase=? AND collection=? AND owner=?", prefix)
            }
            for record in records { try Self.put(db, phase: .writer, record: record) }
            if pending.collection == SyncQuotaPublication.collection {
                let work = try SyncJSON.parse(pending.plaintext)
                if SyncQuotaPublication.containsAmounts(work) {
                    try Self.setMetadata(db, SyncQuotaPublication.fallbackKey, work["quota_fallback"])
                } else {
                    try Self.setMetadata(db, SyncQuotaPublication.fallbackKey, nil)
                    let intent = (try Self.metadata(db, SyncQuotaPublication.intentKey)?.text)
                        .flatMap(SyncQuotaPublication.Intent.init(rawValue:))
                    let deleted = work["changes"]?.items?.contains {
                        $0["id"] == .string("quota") && $0["deleted"] == .bool(true)
                    } ?? false
                    let confirmed = switch intent {
                    case .deleting: deleted
                    case .withdrawing: work["quota_withdrawal"] == .bool(true)
                    case .armed, nil: true
                    }
                    if confirmed {
                        try Self.setMetadata(db, SyncQuotaPublication.intentKey, nil)
                        try Self.setMetadata(db, SyncQuotaPublication.candidateKey, nil)
                    }
                }
            }
            if pending.collection == "usage" {
                if try Self.metadata(db, "usage_retired_heads") != nil {
                    if !head.complete, let repair {
                        try db.run("INSERT OR REPLACE INTO usage_legacy_journal_plan VALUES (1,?)", [.bytes(repair.encoded())])
                    }
                    try Self.setMetadata(db, "usage_retired_heads", nil)
                }
                if head.base == head.number {
                    try db.run("DELETE FROM usage_published")
                    try db.run("DELETE FROM usage_published_projects")
                }
                let changes = try SyncJSON.parse(pending.plaintext)["changes"]?.items ?? []
                for change in changes {
                    guard let id = change["id"]?.text else { continue }
                    if change["deleted"] == .bool(true) {
                        // Keep the current-hour throttle after removing its last part.
                        try db.run("UPDATE usage_published SET digest=X'',acknowledged_at=? WHERE id=?",
                                   [.int(at), .text(id)])
                        try Self.writeProjects(db, id: id, projects: nil)
                    } else if let payload = change["payload"], Self.receiptedUsageKinds.contains(payload["kind"]?.text ?? "") {
                        let digest = try SyncCrypto.sha(payload.encoded())
                        try db.run("INSERT OR REPLACE INTO usage_published VALUES (?,?,?)",
                                   [.text(id), .bytes(digest), .int(at)])
                        try Self.writeProjects(db, id: id, projects: change["local_projects"])
                    }
                }
            }
            let calculated = try Self.digest(db, phase: .writer, scope: head.scope, dirty: Set(records.map(\.bucket)))
            try calculated.verify(head)
            try db.run("INSERT OR REPLACE INTO writers VALUES (?,?)", [.text(head.scope.collection), .bytes(head.wire.encoded())])
            try Self.clear(db, pending: pending)
            try Self.recordPublication(db, collection: pending.collection, at: at)
        }
    }

    package static let rangeTimeSchema = """
        CREATE TABLE IF NOT EXISTS sync_range_times (
          collection TEXT PRIMARY KEY, published INTEGER, received INTEGER
        ) WITHOUT ROWID;
        """

    package static func recordArrival(_ db: SyncDatabase, collection: String, at: Int64) throws {
        guard SyncRecord.known(collection), at > 0 else { return }
        try db.run("""
            INSERT INTO sync_range_times(collection,received) VALUES (?,?)
            ON CONFLICT(collection) DO UPDATE SET received=excluded.received
            """, [.text(collection), .int(at)])
    }

    package static func recordPublication(_ db: SyncDatabase, collection: String, at: Int64) throws {
        guard at > 0 else { return }
        try db.run("""
            INSERT INTO sync_range_times(collection,published) VALUES (?,?)
            ON CONFLICT(collection) DO UPDATE SET published=excluded.published
            """, [.text(collection), .int(at)])
    }
}

package struct SyncUsageReceipt: Sendable {
    package let digest: Data
    package let acknowledgedAt: Int64
}

private struct WeakUsageRead {
    weak var value: SyncUsageReadConnection?
}

/// A pinned WAL read registered with its owning store. Closing waits only
/// for the current page and invalidates every later read.
package final class SyncUsageReadConnection: @unchecked Sendable {
    private let lock = NSLock()
    private var database: SyncDatabase?

    private let disabled: @Sendable () -> Bool

    fileprivate init(url: URL, disabled: @escaping @Sendable () -> Bool) throws {
        self.disabled = disabled
        let db = try SyncDatabase(url: url, flags: SQLITE_OPEN_READONLY)
        try db.exec("BEGIN")
        _ = try db.all("SELECT 1 FROM streams LIMIT 1")
        database = db
    }

    // Retire the handle immediately. An in-flight read owns a strong
    // lease until it observes retirement and unwinds its SQLite statement.
    private let access = NSLock()

    package func close() { lock.withLock { database = nil } }

    package func checkOpen() throws {
        try Task.checkCancellation()
        if disabled() { close() }
        guard lock.withLock({ database != nil }) else { throw SyncProtocolError("usage_snapshot_closed") }
    }

    package func read<T>(_ body: (SyncDatabase) throws -> T) throws -> T {
        try access.withLock {
            try checkOpen()
            guard let handle = lock.withLock({ database }) else { throw SyncProtocolError("usage_snapshot_closed") }
            let result = try body(handle)
            try checkOpen()
            return result
        }
    }
}
