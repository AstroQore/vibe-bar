import Foundation

extension SyncStore {
    static let sessionIndexSchema = """
        CREATE TABLE IF NOT EXISTS remote_session_heads (
          owner TEXT PRIMARY KEY, head INTEGER NOT NULL, base INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS remote_sessions (
          owner TEXT, record BLOB, provider TEXT, session_id TEXT, harness TEXT,
          active INTEGER NOT NULL, body BLOB NOT NULL,
          PRIMARY KEY (owner,record,provider,session_id)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS remote_sessions_recent ON remote_sessions(active);
        CREATE INDEX IF NOT EXISTS remote_sessions_identity ON remote_sessions(owner,provider,session_id,active DESC);
        """

    /// Project only record deltas from verified visible heads. Tombstones use
    /// the record key, as the opaque delete carries no block identifier.
    func indexSessionBlocks(peers: Set<String>) throws {
        let db = try db()
        let projected = Dictionary(uniqueKeysWithValues: try db.all("SELECT owner,head,base FROM remote_session_heads").compactMap { row in
            guard let owner = row[0].text, let head = row[1].int, let base = row[2].int else { return nil as (String, (Int64, Int64))? }
            return (owner, (head, base))
        })
        let incoming = try visibleHeads(collection: SyncSession.collection)
        let removed = Set(projected.keys).subtracting(peers.intersection(incoming.keys))
        let changes = try incoming.compactMap { owner, bytes -> (String, SyncHead)? in
            guard peers.contains(owner) else { return nil }
            let head = try SyncHead(SyncJSON.parse(bytes))
            return projected[owner]?.0 == head.number && projected[owner]?.1 == head.base ? nil : (owner, head)
        }
        guard !removed.isEmpty || !changes.isEmpty else { return }
        try db.transaction {
            for owner in removed {
                try db.run("DELETE FROM remote_sessions WHERE owner=?", [.text(owner)])
                try db.run("DELETE FROM remote_session_heads WHERE owner=?", [.text(owner)])
            }
            for (owner, head) in changes {
                try Task.checkCancellation()
                let reset = projected[owner]?.1 != head.base
                if reset { try db.run("DELETE FROM remote_sessions WHERE owner=?", [.text(owner)]) }
                let after = reset ? 0 : (projected[owner]?.0 ?? 0)
                let changes = try db.all("""
                    SELECT key,payload FROM records WHERE phase=? AND collection=? AND owner=? AND head>?
                    """, [.int(Phase.visible.rawValue), .text(SyncSession.collection), .text(owner), .int(after)])
                for change in changes {
                    try Task.checkCancellation()
                    guard let key = change[0].bytes else { continue }
                    try db.run("DELETE FROM remote_sessions WHERE owner=? AND record=?", [.text(owner), .bytes(key)])
                    guard let bytes = change[1].bytes, bytes.count <= SyncSession.maximumBlockBytes,
                          let wire = try? SyncJSON.parse(bytes), let block = SyncSession.Block(wire) else { continue }
                    for entry in block.entries {
                        try db.run("""
                            INSERT OR REPLACE INTO remote_sessions VALUES (?,?,?,?,?,?,?)
                            """, [.text(owner), .bytes(key), .text(entry.provider.rawValue), .text(entry.id),
                                  .text(entry.harness.rawValue), .int(entry.active), .bytes(try entry.wire.encoded())])
                    }
                }
                try db.run("INSERT OR REPLACE INTO remote_session_heads VALUES (?,?,?)",
                           [.text(owner), .int(head.number), .int(head.base)])
            }
        }
    }

    func sessionRows(since: Int64, through: Int64, owners: Set<String>) throws -> [(String, SyncSession.Entry)] {
        guard !owners.isEmpty else { return [] }
        return try db().all("""
            SELECT owner,harness,active,body FROM remote_sessions WHERE active>=? AND active<=?
            ORDER BY active DESC, owner, provider, session_id
            """, [.int(since), .int(through)]).compactMap { row in
            guard let owner = row[0].text, owners.contains(owner),
                  let harness = row[1].text.flatMap(Harness.init(rawValue:)),
                  let active = row[2].int, let bytes = row[3].bytes, let json = try? SyncJSON.parse(bytes),
                  let value = SyncSession.Entry(json, harness: harness, day: active / 86_400) else { return nil }
            return (owner, value)
        }
    }
}

extension SyncStore {
    func remoteSession(owner: String, provider: SessionProvider, id: String, since: Int64, through: Int64) throws -> SyncSession.Entry? {
        let row = try db().all("""
            SELECT harness,active,body FROM remote_sessions
            WHERE owner=? AND provider=? AND session_id=? AND active>=? AND active<=? ORDER BY active DESC LIMIT 1
            """, [.text(owner), .text(provider.rawValue), .text(id), .int(since), .int(through)]).first
        guard let row, let harness = row[0].text.flatMap(Harness.init(rawValue:)), let activity = row[1].int,
              let bytes = row[2].bytes, let wire = try? SyncJSON.parse(bytes) else { return nil }
        return SyncSession.Entry(wire, harness: harness, day: activity / 86_400)
    }
}
