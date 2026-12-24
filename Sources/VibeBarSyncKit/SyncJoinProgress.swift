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
            try db.exec("""
                DELETE FROM packets;
                DELETE FROM streams WHERE verified IS NULL AND visible IS NULL;
                UPDATE streams SET candidate = verified, dirty = 0 WHERE dirty != 0;
                DELETE FROM records WHERE phase = \(Phase.staged.rawValue);
                DELETE FROM metadata WHERE key IN ('cursor', 'join_checkpoint_resets');
                """)
        }
    }
    /// Only the first member drain may discard an unusable join cursor.
    func rewindPendingJoinDrain() throws {
        guard try metadata(DeviceSyncEngine.joinDrainCollections) != nil else { return }
        try setMetadata("cursor", .string("0"))
    }
}
