import Foundation

extension SyncStore {
    static let legacyUsageIndexSchema = """
        CREATE TABLE IF NOT EXISTS usage_legacy_index_heads (
            owner TEXT NOT NULL, collection TEXT NOT NULL, head INTEGER NOT NULL,
            PRIMARY KEY(owner, collection)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS usage_legacy_rejected_parts (
            owner TEXT NOT NULL, record_key BLOB NOT NULL, subject TEXT NOT NULL,
            PRIMARY KEY(owner, record_key)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS usage_legacy_facts (
            owner TEXT NOT NULL, record_key BLOB NOT NULL, subject TEXT NOT NULL, via TEXT NOT NULL,
            tool TEXT NOT NULL, hour INTEGER NOT NULL, lid TEXT NOT NULL, fact BLOB NOT NULL,
            PRIMARY KEY(owner, record_key, lid)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS usage_legacy_facts_subject ON usage_legacy_facts(owner, subject, via, lid);
        CREATE TABLE IF NOT EXISTS usage_legacy_coverage (
            owner TEXT NOT NULL, record_key BLOB NOT NULL, subject TEXT NOT NULL, via TEXT NOT NULL, payload BLOB NOT NULL,
            PRIMARY KEY(owner, record_key)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS usage_summary_subjects (
            owner TEXT NOT NULL, record_key BLOB NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(owner, record_key)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS usage_summary_handoffs (
            owner TEXT NOT NULL, record_key BLOB NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(owner, record_key)
        ) WITHOUT ROWID;
        """
    static let legacyTrustSchema = """
        CREATE TABLE IF NOT EXISTS usage_legacy_trusted (
            importer TEXT NOT NULL, subject TEXT NOT NULL, head INTEGER NOT NULL, head_hash TEXT NOT NULL,
            coverage BLOB NOT NULL, facts BLOB NOT NULL, PRIMARY KEY(importer, subject)
        ) WITHOUT ROWID;
        """

    private static let trustedFactsSchema = """
        CREATE TABLE IF NOT EXISTS usage_legacy_trusted_facts (
            importer TEXT NOT NULL, subject TEXT NOT NULL, ordinal INTEGER NOT NULL,
            tool TEXT NOT NULL, hour INTEGER NOT NULL, fact BLOB NOT NULL,
            PRIMARY KEY(importer,subject,ordinal)
        ) WITHOUT ROWID;
        """

    static func prepareLegacyTrust(_ db: SyncDatabase) throws {
        try db.exec(legacyTrustSchema)
        try db.exec(trustedFactsSchema)
        let scopedKeys: [SyncDatabase.Value] = [.text("usage_legacy_subject_keys_v2")]
        if try db.all("SELECT 1 FROM metadata WHERE key=?", scopedKeys).isEmpty {
            try db.transaction {
                try db.run("DELETE FROM usage_legacy_index_heads WHERE collection=?", [.text(SyncCollection.usage)])
                try db.run("INSERT INTO metadata VALUES (?,?)", scopedKeys + [.bytes(SyncJSON.bool(true).encoded())])
            }
        }
        let marker: [SyncDatabase.Value] = [.text("usage_trusted_facts_v1")]
        guard try db.all("SELECT 1 FROM metadata WHERE key=?", marker).isEmpty else { return }
        try db.transaction {
            // Migrate and record completion together so a restart can retry.
            // Later opens do not scan the trusted payloads.
            try db.exec("""
                INSERT OR IGNORE INTO usage_legacy_trusted_facts
                SELECT t.importer,t.subject,CAST(f.key AS INTEGER),json_extract(f.value,'$.tool'),
                       json_extract(f.value,'$.fact.t') - json_extract(f.value,'$.fact.t') % 3600,
                       CAST(json_extract(f.value,'$.fact') AS BLOB)
                FROM usage_legacy_trusted t, json_each(CAST(t.facts AS TEXT)) f WHERE length(t.facts)>2;
                UPDATE usage_legacy_trusted SET facts=X'5B5D' WHERE length(facts)>2;
                """)
            try db.run("INSERT INTO metadata VALUES (?,?)", marker + [.bytes(try SyncJSON.bool(true).encoded())])
        }
    }

    struct LegacyUsageIndexSnapshot: Sendable {
        var feeds: [UsageSummaryInput.LegacyFeed] = []
        var trusted: [UsageSummaryInput.TrustedLegacySet] = []
        var subjects: [UsageSummaryInput.SubjectRevision] = []
        var handoffs: [UsageSummaryInput.HandoffRecord] = []
    }

    func legacyUsageIndex(usageOwners: Set<String>, summaryOwners: Set<String>, readHistory: Bool = true) throws -> LegacyUsageIndexSnapshot {
        let db = try db()
        try db.exec(Self.legacyTrustSchema)
        var snapshot = LegacyUsageIndexSnapshot()
        try db.transaction {
            for owner in usageOwners.sorted() {
                guard let (head, advanced) = try Self.advanceLegacyIndex(db, owner: owner, collection: "usage"),
                      advanced || readHistory else { continue }
                if advanced { try setMetadata("usage_authority_legacy_generation", .string(UUID().uuidString)) }
                let binding: [SyncDatabase.Value] = [.text(owner)]
                for row in try db.all("""
                    SELECT subject,via,payload FROM usage_legacy_coverage WHERE owner=?
                    """, binding) {
                    guard let subject = row[0].text, let via = row[1].text, let bytes = row[2].bytes else { continue }
                    let body = try SyncJSON.parse(bytes)
                    guard var coverage = UsageSummaryInput.coverage(body) else { continue }
                    coverage.hasRejectedPart = !(try db.all("""
                        SELECT 1 FROM usage_legacy_rejected_parts WHERE owner=? AND subject=? LIMIT 1
                        """, binding + [.text(subject)])).isEmpty
                    let facts = try db.all("""
                        SELECT tool,hour,fact FROM usage_legacy_facts WHERE owner=? AND subject=? AND via=? ORDER BY lid
                        """, binding + [.text(subject), .text(via)]).compactMap { try Self.decodeIndexedLegacyFact($0) }
                    if readHistory { snapshot.feeds.append(.init(importer: owner, subject: subject, via: via, head: head.number,
                                                headHash: head.checkpoint.hash, coverage: coverage, facts: facts)) }
                    if advanced, !coverage.hasRejectedPart { _ = try Self.verifyLegacyIndex(db, owner: owner, subject: subject, head: head.number,
                                                   hash: head.checkpoint.hash, coverage: body, facts: facts) }
                }
            }
            for owner in summaryOwners.sorted() {
                _ = try Self.advanceLegacyIndex(db, owner: owner, collection: SyncCollection.usageSummary)
                for row in try db.all("SELECT payload FROM usage_summary_subjects WHERE owner=?", [.text(owner)]) {
                    if let bytes = row[0].bytes, let value = UsageSummaryInput.subjectRevision(try SyncJSON.parse(bytes), owner: owner) {
                        snapshot.subjects.append(value)
                    }
                }
                for row in try db.all("SELECT payload FROM usage_summary_handoffs WHERE owner=?", [.text(owner)]) {
                    if let bytes = row[0].bytes, let value = UsageSummaryInput.handoff(try SyncJSON.parse(bytes), owner: owner) {
                        snapshot.handoffs.append(value)
                    }
                }
            }
            if readHistory { snapshot.trusted = try Self.loadTrustedLegacyIndex(db) }
        }
        return snapshot
    }

    /// Coverage metadata for the snapshot. The matching facts remain in
    /// the pinned reader and are addressed by importer, subject and via.
    static func authorityLegacyCoverage(_ db: SyncDatabase, owner: String, head: SyncHead)
        throws -> [UsageSummaryInput.LegacyFeed] {
        let binding: [SyncDatabase.Value] = [.text(owner)]
        var feeds: [UsageSummaryInput.LegacyFeed] = []
        try db.rows("SELECT subject,via,payload FROM usage_legacy_coverage WHERE owner=?", binding) { row in
            try Task.checkCancellation()
            guard let subject = row[0].text, let via = row[1].text, let bytes = row[2].bytes,
                  var coverage = UsageSummaryInput.coverage(try SyncJSON.parse(bytes)) else {
                throw SyncProtocolError("usage_legacy_index_row")
            }
            coverage.hasRejectedPart = !(try db.all("""
                SELECT 1 FROM usage_legacy_rejected_parts WHERE owner=? AND subject=? LIMIT 1
                """, binding + [.text(subject)])).isEmpty
            feeds.append(.init(importer: owner, subject: subject, via: via, head: head.number,
                               headHash: head.checkpoint.hash, coverage: coverage, facts: []))
        }
        return feeds
    }

    private static func advanceLegacyIndex(_ db: SyncDatabase, owner: String, collection: String) throws -> (SyncHead, Bool)? {
        let scope: [SyncDatabase.Value] = [.text(owner), .text(collection)]
        let old = try db.all("SELECT head FROM usage_legacy_index_heads WHERE owner=? AND collection=?", scope)
            .first?.first?.int ?? 0
        guard let bytes = try db.all("SELECT visible FROM streams WHERE owner=? AND collection=?", scope)
            .first?.first?.bytes else { return nil }
        let head = try SyncHead(SyncJSON.parse(bytes))
        guard head.number > old else { return (head, false) }
        let usage = collection == "usage"
        let tables = usage ? ["usage_legacy_facts", "usage_legacy_coverage", "usage_legacy_rejected_parts"] : ["usage_summary_subjects", "usage_summary_handoffs"]
        if old == 0 || head.base > old {
            for table in tables { try db.run("DELETE FROM \(table) WHERE owner=?", [.text(owner)]) }
        }
        try db.rows("""
            SELECT key,payload FROM records WHERE owner=? AND collection=? AND phase=? AND head>?
            """, scope + [.int(Phase.visible.rawValue), .int(old)]) { row in
            try Task.checkCancellation()
            guard let key = row[0].bytes else { return }
            let record: [SyncDatabase.Value] = [.text(owner), .bytes(key)]
            for table in tables { try db.run("DELETE FROM \(table) WHERE owner=? AND record_key=?", record) }
            guard let bytes = row[1].bytes, let body = try? SyncJSON.parse(bytes) else { return }
            switch body["kind"]?.text {
            case "local_legacy_part_rejected" where usage:
                if let subject = body["subject"]?.text {
                    try db.run("INSERT INTO usage_legacy_rejected_parts VALUES (?,?,?)", record + [.text(subject)])
                }
            case "usage_legacy_hour" where usage:
                guard let part = UsageSummaryInput.legacyHour(body) else { return }
                for fact in part.facts {
                    try db.run("INSERT INTO usage_legacy_facts VALUES (?,?,?,?,?,?,?,?)",
                               record + [.text(part.subject), .text(part.via), .text(part.tool), .int(part.hour),
                                         .text(fact.lid), .bytes(fact.json.encoded())])
                }
            case "usage_legacy_coverage" where usage:
                guard let c = UsageSummaryInput.coverage(body) else { return }
                try db.run("INSERT INTO usage_legacy_coverage VALUES (?,?,?,?,?)",
                           record + [.text(c.subject), .text(c.via), .bytes(bytes)])
            case "usage_summary_subject" where !usage:
                guard UsageSummaryInput.subjectRevision(body, owner: owner) != nil else { return }
                try db.run("INSERT INTO usage_summary_subjects VALUES (?,?,?)", record + [.bytes(bytes)])
            case "usage_summary_handoff" where !usage:
                guard UsageSummaryInput.handoff(body, owner: owner) != nil else { return }
                try db.run("INSERT INTO usage_summary_handoffs VALUES (?,?,?)", record + [.bytes(bytes)])
            default: break
            }
        }
        try db.run("INSERT OR REPLACE INTO usage_legacy_index_heads VALUES (?,?,?)", scope + [.int(head.number)])
        return (head, true)
    }

    static func decodeIndexedLegacyFact(_ row: [SyncDatabase.Value], retainPayload: Bool = true) throws -> UsageSummaryInput.LegacyFact? {
        guard let tool = row[0].text, let hour = row[1].int, let bytes = row[2].bytes else { return nil }
        return try UsageSummaryInput.legacyFact(SyncJSON.parse(bytes), tool: tool, hour: hour, retainPayload: retainPayload)
    }

    /// The trusted copy is independent of the rebuildable index.
    private static func verifyLegacyIndex(_ db: SyncDatabase, owner: String, subject: String, head: Int64,
                                          hash: String, coverage body: SyncJSON,
                                          facts: [UsageSummaryInput.LegacyFact]) throws -> Bool {
        guard let coverage = UsageSummaryInput.coverage(body), coverage.subject == subject,
              SyncUsageSummary.coverageMatches(coverage, facts: facts) else { return false }
        let sorted = facts.sorted { $0.lid.utf8.lexicographicallyPrecedes($1.lid.utf8) }
        let key: [SyncDatabase.Value] = [.text(owner), .text(subject)]
        let previous = try db.all("SELECT head FROM usage_legacy_trusted WHERE importer=? AND subject=?", key).first?.first?.int
        if let previous, previous >= head { return true }
        try db.run("INSERT OR REPLACE INTO usage_legacy_trusted VALUES (?,?,?,?,?,?)",
                   key + [.int(head), .text(hash), .bytes(body.encoded()), .bytes(Data("[]".utf8))])
        try db.run("DELETE FROM usage_legacy_trusted_facts WHERE importer=? AND subject=?", key)
        for (position, fact) in sorted.enumerated() {
            try db.run("INSERT INTO usage_legacy_trusted_facts VALUES (?,?,?,?,?,?)",
                       key + [.int(Int64(position)), .text(fact.tool), .int(fact.t - fact.t % 3600), .bytes(fact.json.encoded())])
        }
        return true
    }

    static func trustedLegacyCoverage(_ db: SyncDatabase, owner: String? = nil, before head: Int64 = 0)
        throws -> [UsageSummaryInput.TrustedLegacySet] {
        let sql = "SELECT importer,subject,head,head_hash,coverage FROM usage_legacy_trusted"
        let rows = try owner.map { try db.all(sql + " WHERE importer=? AND head<?", [.text($0), .int(head)]) }
            ?? db.all(sql)
        return try rows.compactMap { row in
            guard let importer = row[0].text, let subject = row[1].text, let head = row[2].int, let hash = row[3].text,
                  let body = row[4].bytes, let coverage = UsageSummaryInput.coverage(try SyncJSON.parse(body)) else { return nil }
            return UsageSummaryInput.TrustedLegacySet(importer: importer, subject: subject, head: head,
                                                       headHash: hash, coverage: coverage, facts: [])
        }
    }

    static func loadTrustedLegacyIndex(_ db: SyncDatabase) throws -> [UsageSummaryInput.TrustedLegacySet] {
        try trustedLegacyCoverage(db).compactMap { entry in
            var entry = entry
            try db.rows("""
                SELECT tool,hour,fact FROM usage_legacy_trusted_facts WHERE importer=? AND subject=? ORDER BY ordinal
                """, [.text(entry.importer), .text(entry.subject)]) { row in
                if let fact = try decodeIndexedLegacyFact(row) { entry.facts.append(fact) }
            }
            return SyncUsageSummary.coverageMatches(entry.coverage, facts: entry.facts) ? entry : nil
        }
    }

#if DEBUG
    func verifyLegacyIndex(owner: String, subject: String, head: Int64, hash: String,
                           coverage: SyncJSON, parts: [SyncJSON]) throws -> Bool {
        let db = try db()
        try Self.prepareLegacyTrust(db)
        return try db.transaction { try Self.verifyLegacyIndex(db, owner: owner, subject: subject, head: head, hash: hash, coverage: coverage,
                                          facts: parts.compactMap(UsageSummaryInput.legacyHour).flatMap(\.facts)) }
    }

    func trustedLegacyIndex() throws -> [UsageSummaryInput.TrustedLegacySet] {
        try Self.loadTrustedLegacyIndex(db())
    }
#endif
}
