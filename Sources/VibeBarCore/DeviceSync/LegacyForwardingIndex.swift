import CryptoKit
import Foundation

extension LegacyUsageForwarding {
    struct IndexedFact: Sendable {
        let lid: String
        let hash: String
        let t: Int64
        let tool: String
    }

    struct IndexedPart: Sendable {
        let subject: String
        let tool: String
        let hour: Int64
        let facts: [IndexedFact]

        init(subject: String, tool: String, hour: Int64, facts: [IndexedFact]) {
            self.subject = subject
            self.tool = tool
            self.hour = hour
            self.facts = facts
        }

        init(_ part: UsageSummaryInput.LegacyHourPart) {
            self.init(subject: part.subject, tool: part.tool, hour: part.hour, facts: part.facts.map {
                .init(lid: $0.lid, hash: $0.hash, t: $0.t, tool: $0.tool)
            })
        }
    }

    struct Evidence: Equatable, Sendable {
        let count: Int64
        let first: Int64?
        let last: Int64?
        let digest: String
    }

    struct IndexedMutation: Sendable {
        let id: String
        let digest: Data?
        let part: IndexedPart?
    }
}

extension SyncStore {
    typealias IndexedPart = LegacyUsageForwarding.IndexedPart
    typealias IndexedMutation = LegacyUsageForwarding.IndexedMutation
    typealias Evidence = LegacyUsageForwarding.Evidence

    // The existing SQLite "via" columns hold the subject key for scoped parts.
    // Version the binding so the derived producer-keyed index is rebuilt.
    static let legacyForwardingIndexSchema = """
        CREATE TABLE IF NOT EXISTS legacy_forward_index_scope (binding BLOB PRIMARY KEY) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS legacy_forward_index_parts (
            via TEXT NOT NULL, id TEXT NOT NULL, subject TEXT NOT NULL, tool TEXT NOT NULL, hour INTEGER NOT NULL,
            digest BLOB NOT NULL, PRIMARY KEY(via,id)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS legacy_forward_index_facts (
            via TEXT NOT NULL, lid TEXT NOT NULL, id TEXT NOT NULL, hash TEXT NOT NULL, t INTEGER NOT NULL, digest_input BLOB NOT NULL,
            PRIMARY KEY(via,lid,id)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS legacy_forward_index_facts_part ON legacy_forward_index_facts(via,id);
        CREATE TABLE IF NOT EXISTS legacy_forward_index_integrity (
            via TEXT NOT NULL, id TEXT NOT NULL, count INTEGER NOT NULL, PRIMARY KEY(via,id)
        ) WITHOUT ROWID;
        CREATE TRIGGER IF NOT EXISTS legacy_forward_index_insert AFTER INSERT ON legacy_forward_index_facts BEGIN
            DELETE FROM legacy_forward_index_integrity WHERE via=NEW.via AND id=NEW.id;
        END;
        CREATE TRIGGER IF NOT EXISTS legacy_forward_index_delete AFTER DELETE ON legacy_forward_index_facts BEGIN
            DELETE FROM legacy_forward_index_integrity WHERE via=OLD.via AND id=OLD.id;
        END;
        CREATE TRIGGER IF NOT EXISTS legacy_forward_index_update AFTER UPDATE ON legacy_forward_index_facts BEGIN
            DELETE FROM legacy_forward_index_integrity WHERE via=OLD.via AND id=OLD.id;
            DELETE FROM legacy_forward_index_integrity WHERE via=NEW.via AND id=NEW.id;
        END;
        """

    func prepareLegacyForwardingIndex(binding: SyncJSON) throws {
        let db = try db()
        try db.exec(Self.legacyForwardingIndexSchema)
        let encoded = try binding.setting("index_version", .int(2)).encoded()
        if try db.all("SELECT 1 FROM legacy_forward_index_scope WHERE binding=?", [.bytes(encoded)]).isEmpty {
            try db.transaction {
                try db.exec("""
                    DELETE FROM legacy_forward_index_facts;
                    DELETE FROM legacy_forward_index_parts;
                    DELETE FROM legacy_forward_index_scope;
                    DELETE FROM legacy_forward_index_integrity;
                    """)
                try db.run("INSERT INTO legacy_forward_index_scope VALUES (?)", [.bytes(encoded)])
            }
        }
    }

    func legacyForwardingPartDigests(subject: String) throws -> [String: Data]? {
        let db = try db()
        let key: [SyncDatabase.Value] = [.text(subject)]
        let actual = try legacyForwardingIndexedCount(subject: subject)
        let expected = try db.all("SELECT COALESCE(SUM(count),0) FROM legacy_forward_index_integrity WHERE via=?", key)
            .first?.first?.int
        guard actual == expected else { return nil }
        return try Dictionary(uniqueKeysWithValues: db.all("""
            SELECT p.id,p.digest FROM legacy_forward_index_parts p
            JOIN legacy_forward_index_integrity i ON i.via=p.via AND i.id=p.id WHERE p.via=?
            """, key).compactMap { row in
            guard let id = row[0].text, let digest = row[1].bytes else { return nil }
            return (id, digest)
        })
    }

    func legacyForwardingIndexedParts(subject: String, hours: Set<Int64>? = nil, includeFacts: Bool = true) throws -> [String: IndexedPart] {
        let db = try db()
        var facts: [String: [LegacyUsageForwarding.IndexedFact]] = [:]
        if includeFacts { try db.rows("""
            SELECT f.id,f.lid,f.hash,f.t,p.tool FROM legacy_forward_index_facts f
            JOIN legacy_forward_index_parts p ON p.via=f.via AND p.id=f.id WHERE f.via=?
            """, [.text(subject)]) { row in
            guard let id = row[0].text, let lid = row[1].text, let hash = row[2].text,
                  let t = row[3].int, let tool = row[4].text else { throw SyncProtocolError("legacy_index") }
            facts[id, default: []].append(.init(lid: lid, hash: hash, t: t, tool: tool))
        } }
        return try Dictionary(uniqueKeysWithValues: db.all(
            "SELECT id,subject,tool,hour FROM legacy_forward_index_parts WHERE via=?", [.text(subject)]
        ).compactMap { row in
            guard let id = row[0].text, let subject = row[1].text, let tool = row[2].text,
                  let hour = row[3].int, hours?.contains(hour) != false else { return nil }
            return (id, IndexedPart(subject: subject, tool: tool, hour: hour, facts: facts[id] ?? []))
        })
    }

    func replaceLegacyForwardingIndex(subject: String, parts: [IndexedMutation]) throws {
        let db = try db()
        try db.transaction {
            try db.run("DELETE FROM legacy_forward_index_facts WHERE via=?", [.text(subject)])
            try db.run("DELETE FROM legacy_forward_index_parts WHERE via=?", [.text(subject)])
            try db.run("DELETE FROM legacy_forward_index_integrity WHERE via=?", [.text(subject)])
            try Self.applyLegacyForwardingIndex(db, subject: subject, changes: parts)
        }
    }

    func finishIndexedLegacyJournal(subject: String, changes: [IndexedMutation]) throws {
        let db = try db()
        try db.transaction {
            try Self.applyLegacyForwardingIndex(db, subject: subject, changes: changes)
            try db.exec("DELETE FROM usage_legacy_journal; DELETE FROM usage_legacy_journal_plan;")
        }
    }

    func legacyForwardingIndexedCount(subject: String) throws -> Int64 {
        try db().all("SELECT COUNT(*) FROM legacy_forward_index_facts WHERE via=?", [.text(subject)])
            .first?.first?.int ?? 0
    }

    func projectedLegacyEvidence(subject: String, changes: [IndexedMutation]) throws -> Evidence {
        let db = try db()
        try db.exec("SAVEPOINT project_forwarded_facts")
        defer { try? db.exec("ROLLBACK TO project_forwarded_facts; RELEASE project_forwarded_facts;") }
        try Self.applyLegacyForwardingIndex(db, subject: subject, changes: changes)
        var hasher = SHA256()
        var count: Int64 = 0
        var first: Int64?
        var last: Int64?
        var previous: String?
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)
        try db.rows("""
            SELECT lid,digest_input,t FROM legacy_forward_index_facts WHERE via=? ORDER BY lid,id
            """, [.text(subject)]) { row in
            guard let lid = row[0].text, let input = row[1].bytes, let t = row[2].int,
                  previous != lid else { throw SyncProtocolError("legacy_index_duplicate") }
            previous = lid
            count += 1
            first = min(first ?? t, t)
            last = max(last ?? t, t)
            buffer.append(input)
            if buffer.count >= 64 * 1024 {
                hasher.update(data: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        hasher.update(data: buffer)
        return .init(count: count, first: first, last: last, digest: SyncCrypto.b64(Data(hasher.finalize())))
    }

    private static func applyLegacyForwardingIndex(_ db: SyncDatabase, subject: String, changes: [IndexedMutation]) throws {
        for change in changes {
            let key: [SyncDatabase.Value] = [.text(subject), .text(change.id)]
            try db.run("DELETE FROM legacy_forward_index_facts WHERE via=? AND id=?", key)
            try db.run("DELETE FROM legacy_forward_index_parts WHERE via=? AND id=?", key)
            try db.run("DELETE FROM legacy_forward_index_integrity WHERE via=? AND id=?", key)
            guard let part = change.part, let digest = change.digest else { continue }
            try db.run("INSERT INTO legacy_forward_index_parts VALUES (?,?,?,?,?,?)",
                       key + [.text(part.subject), .text(part.tool), .int(part.hour), .bytes(digest)])
            for fact in part.facts {
                try db.run("INSERT INTO legacy_forward_index_facts(via,id,lid,hash,t,digest_input) VALUES (?,?,?,?,?,?)",
                           key + [.text(fact.lid), .text(fact.hash), .int(fact.t),
                                  .bytes(SyncCrypto.fields(.text(fact.lid), .text(fact.hash)))])
            }
            try db.run("INSERT INTO legacy_forward_index_integrity VALUES (?,?,?)", key + [.int(Int64(part.facts.count))])
        }
    }
}
