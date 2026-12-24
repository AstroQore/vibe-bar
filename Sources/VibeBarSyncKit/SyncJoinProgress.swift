/// Keep Relay response errors distinct from the same public error returned
/// when a join request ended without a response.
enum SyncJoinRequest {
    @TaskLocal static var distinguishInterruption = false

    struct Interrupted: Error {
        let underlying: SyncRelayError
    }
}

extension SyncStore {
    /// Roll back staged feed data while retaining the verified roster,
    /// redeemed accept and local identity.
    func resetStagedJoinProgress() throws {
        let db = try db()
        try syncRequire(try metadata("configuration")?["phase"] == .string("joining"), "not_configured")
        // Every applied page commits a cursor, including a permission rewind.
        if try cursor() == "0" {
            let staged = try db.all("""
                SELECT 1 WHERE EXISTS (SELECT 1 FROM packets)
                    OR EXISTS (SELECT 1 FROM records WHERE phase = \(Phase.staged.rawValue))
                    OR EXISTS (SELECT 1 FROM streams WHERE dirty != 0)
                """)
            guard !staged.isEmpty else { return }
        }
        try db.transaction {
            try Self.discardStagedJoinFeed(in: db)
            try db.exec("DELETE FROM metadata WHERE key IN ('cursor', 'join_checkpoint_resets')")
        }
    }

    private static let joinDrainReplayed = "join_drain_replayed"

    /// Preserve trusted state and take the ordinary member replay path once.
    /// An optional reader restricts this to detectable incomplete streams.
    func replayPendingJoinDrain(incompleteFor reader: SyncRoster.Device? = nil) throws -> Bool {
        guard try metadata(DeviceSyncEngine.joinDrainCollections) != nil,
              try metadata(Self.joinDrainReplayed) == nil else { return false }
        let db = try db()
        if let reader, try !hasIncompleteJoinStream(for: reader, in: db) { return false }
        try db.transaction {
            try Self.discardStagedJoinFeed(in: db)
            try setMetadata("cursor", .string("0"))
            try setMetadata(Self.joinDrainReplayed, .bool(true))
        }
        return true
    }

    private func hasIncompleteJoinStream(for reader: SyncRoster.Device, in db: SyncDatabase) throws -> Bool {
        let incomplete = try db.all("""
            SELECT DISTINCT collection FROM streams
            WHERE state = 'incomplete' AND (verified IS NULL OR candidate IS NOT verified)
            """)
        if incomplete.contains(where: { $0.first?.text.map(reader.reads) == true }) { return true }

        // Like refreshStates, compare advertised heads from visible heartbeats
        // against verified checkpoints, even when the stream itself was omitted.
        let owners = try db.all("SELECT owner FROM streams WHERE collection = 'device' AND visible IS NOT NULL")
        guard !owners.isEmpty else { return false }
        let verified = try checkpoints()
        for owner in owners.compactMap({ $0.first?.text }) {
            let claims = try visible(owner: owner, collection: "device", limit: 1).first?["heads"]?.dictionary ?? [:]
            if claims.contains(where: { key, value in
                reader.reads(key.text) && (verified[owner]?[key.text]?.number ?? 0) < (value.number ?? 0)
            }) { return true }
        }
        return false
    }

    func finishPendingJoinDrain() throws {
        try setMetadata([(DeviceSyncEngine.joinDrainCollections, nil), (Self.joinDrainReplayed, nil)])
    }

    private static func discardStagedJoinFeed(in db: SyncDatabase) throws {
        try db.exec("""
            DELETE FROM packets;
            DELETE FROM records WHERE phase = \(Phase.staged.rawValue);
            DELETE FROM buckets WHERE phase = \(Phase.staged.rawValue);
            DELETE FROM streams WHERE verified IS NULL AND visible IS NULL;
            UPDATE streams SET candidate = verified, dirty = 0,
                state = CASE WHEN verified = visible THEN 'current'
                             WHEN verified IS NOT NULL THEN 'incomplete'
                             ELSE state END;
            """)
    }
}
