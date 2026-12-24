import Foundation

extension SyncStore {
    static let legacyUsageJournalSchema = """
        CREATE TABLE IF NOT EXISTS usage_legacy_journal_plan (
            id INTEGER PRIMARY KEY CHECK(id=1), body BLOB NOT NULL
        );
        CREATE TABLE IF NOT EXISTS usage_legacy_journal (
            id TEXT PRIMARY KEY, via TEXT NOT NULL, tool TEXT, hour INTEGER, part INTEGER,
            digest BLOB, lids BLOB NOT NULL, batch INTEGER NOT NULL,
            state TEXT NOT NULL CHECK(state IN ('intended','confirmed'))
        ) WITHOUT ROWID;
        """

    func legacyUsageJournal() throws -> SyncJSON? {
        try db().all("SELECT body FROM usage_legacy_journal_plan WHERE id=1")
            .first?.first?.bytes.map(SyncJSON.parse)
    }

    func beginLegacyUsageJournal(_ plan: SyncJSON) throws {
        let db = try db()
        guard let via = plan["via"]?.text, let chunks = plan["chunks"]?.items else {
            throw SyncProtocolError("legacy_journal")
        }
        try db.transaction {
            try db.run("DELETE FROM usage_legacy_journal")
            try db.run("INSERT OR REPLACE INTO usage_legacy_journal_plan VALUES (1,?)", [.bytes(plan.encoded())])
            for (batch, chunk) in chunks.enumerated() {
                for item in chunk.items ?? [] {
                    guard let id = item["id"]?.text else { throw SyncProtocolError("legacy_journal") }
                    let payload = item["deleted"] == .bool(true) ? nil : item["payload"]
                    let digest = try payload.map { SyncCrypto.sha(try $0.encoded()) }
                    let lids = payload?["facts"]?.items?.compactMap { $0["lid"]?.text.map(SyncJSON.string) } ?? []
                    let path = id.split(separator: "/")
                    let hour = path.count == 5 ? UsageSummaryInput.hourValue("\(path[3]):00:00Z") : nil
                    let part = path.count == 5 ? Int64(path[4]) : nil
                    try db.run("""
                        INSERT INTO usage_legacy_journal VALUES (?,?,?,?,?,?,?,?,'intended')
                        """, [.text(id), .text(via), path.count == 5 ? .text(String(path[2])) : .null,
                              hour.map(SyncDatabase.Value.int) ?? .null, part.map(SyncDatabase.Value.int) ?? .null,
                              digest.map(SyncDatabase.Value.bytes) ?? .null, .bytes(SyncJSON.array(lids).encoded()),
                              .int(Int64(batch))])
                }
            }
        }
    }

    func confirmLegacyUsageJournal(through batch: Int64) throws {
        try db().run("UPDATE usage_legacy_journal SET state='confirmed' WHERE batch<=? AND state='intended'", [.int(batch)])
    }

    func markLegacyUsageJournalForRepair(_ plan: SyncJSON) throws {
        try db().run("UPDATE usage_legacy_journal_plan SET body=? WHERE id=1", [.bytes(plan.encoded())])
    }

    func clearLegacyUsageJournal() throws {
        let db = try db()
        try db.transaction {
            try db.run("DELETE FROM usage_legacy_journal")
            try db.run("DELETE FROM usage_legacy_journal_plan")
        }
    }
}
