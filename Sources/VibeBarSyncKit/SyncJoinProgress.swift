extension SyncStore {
    /// Roll back a damaged feed checkpoint without discarding the redeemed
    /// pairing or its credentials. A joining store has never drained a page.
    func resetStagedJoinProgress() throws {
        let db = try db()
        try db.transaction {
            try syncRequire(try metadata("configuration")?["phase"] == .string("joining"), "not_configured")
            try db.exec("""
                DELETE FROM rosters;
                DELETE FROM packets;
                DELETE FROM streams;
                DELETE FROM records WHERE phase = \(Phase.staged.rawValue);
                DELETE FROM metadata WHERE key = 'cursor';
                """)
        }
    }
}
