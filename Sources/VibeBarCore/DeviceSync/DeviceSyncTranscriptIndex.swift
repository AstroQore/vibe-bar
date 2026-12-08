import Foundation

extension SyncStore {
    static let transcriptIndexSchema = """
        CREATE TABLE IF NOT EXISTS remote_transcript_heads (
          owner TEXT PRIMARY KEY, head INTEGER NOT NULL, base INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS remote_transcripts (
          owner TEXT, record BLOB, bucket INTEGER NOT NULL, provider TEXT NOT NULL, session_id TEXT NOT NULL, active INTEGER NOT NULL,
          PRIMARY KEY (owner,record)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS remote_transcript_lookup ON remote_transcripts(owner,provider,session_id,active DESC);
        """

    func indexTranscripts(peers: Set<String>) throws {
        let db = try db()
        let known: [String: (Int64, Int64)] = Dictionary(uniqueKeysWithValues: try db.all("""
            SELECT owner,head,base FROM remote_transcript_heads
            """).compactMap { row in
            guard let owner = row[0].text, let head = row[1].int, let base = row[2].int else { return nil }
            return (owner, (head, base))
        })
        let incoming = try visibleHeads(collection: SyncTranscript.collection)
        let removed = Set(known.keys).subtracting(peers.intersection(incoming.keys))
        let changes = try incoming.compactMap { owner, bytes -> (String, SyncHead)? in
            guard peers.contains(owner) else { return nil }
            let head = try SyncHead(SyncJSON.parse(bytes))
            return known[owner]?.0 == head.number && known[owner]?.1 == head.base ? nil : (owner, head)
        }
        guard !changes.isEmpty || !removed.isEmpty else { return }
        try db.transaction {
            for owner in removed {
                try db.run("DELETE FROM remote_transcript_heads WHERE owner=?", [.text(owner)])
                try db.run("DELETE FROM remote_transcripts WHERE owner=?", [.text(owner)])
            }
            for (owner, head) in changes {
                try Task.checkCancellation()
                let reset = known[owner]?.1 != head.base
                if reset { try db.run("DELETE FROM remote_transcripts WHERE owner=?", [.text(owner)]) }
                let rows = try db.all("""
                    SELECT key,payload FROM records WHERE phase=? AND collection=? AND owner=? AND head>?
                    """, [.int(Phase.visible.rawValue), .text(SyncTranscript.collection), .text(owner),
                          .int(reset ? 0 : known[owner]?.0 ?? 0)])
                for row in rows {
                    try Task.checkCancellation()
                    guard let key = row[0].bytes else { continue }
                    try db.run("DELETE FROM remote_transcripts WHERE owner=? AND record=?", [.text(owner), .bytes(key)])
                    guard let data = row[1].bytes, data.count <= SyncTranscript.maxPayloadBytes,
                          let payload = try? SyncJSON.parse(data), let session = SyncTranscript.key(payload),
                          let activity = payload["active_at"]?.number, (1...32_503_680_000).contains(activity) else { continue }
                    try db.run("INSERT OR REPLACE INTO remote_transcripts VALUES (?,?,?,?,?,?)",
                               [.text(owner), .bytes(key), .int(Int64(key.first ?? 0)), .text(session.provider.rawValue), .text(session.id), .int(activity)])
                }
                try db.run("INSERT OR REPLACE INTO remote_transcript_heads VALUES (?,?,?)",
                           [.text(owner), .int(head.number), .int(head.base)])
            }
        }
    }

    func expireTranscriptPayloads(before floor: Int64) throws {
        let db = try db()
        let rows = try db.all("SELECT owner,record,bucket FROM remote_transcripts WHERE active<?", [.int(floor)])
        guard !rows.isEmpty else { return }
        try db.transaction {
            for row in rows {
                try db.run("""
                    UPDATE records SET payload=NULL WHERE collection='transcript' AND owner=? AND key=? AND bucket=?
                    """, row)
            }
            try db.run("DELETE FROM remote_transcripts WHERE active<?", [.int(floor)])
        }
    }

    func visibleRequestPayloads(owner: String) throws -> [SyncJSON] {
        try db().all("""
            SELECT payload FROM records WHERE phase=? AND collection='request' AND owner=?
              AND payload IS NOT NULL AND LENGTH(payload)>2 AND LENGTH(payload)<=4096
            ORDER BY head DESC LIMIT 1024
            """, [.int(Phase.visible.rawValue), .text(owner)]).compactMap { row in
            guard let data = row[0].bytes else { return nil }
            return try? SyncJSON.parse(data)
        }
    }

    func transcript(owner: String, key: SyncTranscript.Key, now: Int64) throws -> SyncTranscript.Body? {
        let rows = try db().all("""
            SELECT r.payload FROM remote_transcripts t INNER JOIN records r
              ON r.phase=? AND r.collection=? AND r.owner=t.owner AND r.bucket=t.bucket
              AND r.key=t.record
            WHERE t.owner=? AND t.provider=? AND t.session_id=? AND t.active>=? AND t.active<=?
            ORDER BY t.active DESC LIMIT 4
            """,
            [.int(Phase.visible.rawValue), .text(SyncTranscript.collection), .text(owner),
             .text(key.provider.rawValue), .text(key.id), .int(now - SyncSession.retainedSeconds), .int(now + 300)])
        for row in rows {
            guard let data = row[0].bytes, data.count <= SyncTranscript.maxPayloadBytes,
                  let wire = try? SyncJSON.parse(data), let body = SyncTranscript.Body(wire, now: now)
            else { continue }
            return body
        }
        return nil
    }
}
