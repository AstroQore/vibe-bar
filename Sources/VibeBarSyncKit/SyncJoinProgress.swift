extension SyncStore {
    static let joinCheckpointResets = "join_checkpoint_resets"
    private static let maximumJoinCheckpointResets: Int64 = 3

    /// A replay discards staged data but retains the verified roster as
    /// a trust floor, along with the redeemed pairing and its credentials.
    func resetStagedJoinProgress() throws -> Bool {
        let db = try db()
        return try db.transaction {
            try syncRequire(try metadata("configuration")?["phase"] == .string("joining"), "not_configured")
            let resets = try metadata(Self.joinCheckpointResets)?.integer() ?? 0
            guard resets < Self.maximumJoinCheckpointResets else { return false }
            try db.exec("""
                DELETE FROM packets;
                DELETE FROM streams;
                DELETE FROM records WHERE phase = \(Phase.staged.rawValue);
                DELETE FROM metadata WHERE key = 'cursor';
                """)
            try setMetadata(Self.joinCheckpointResets, .int(resets + 1))
            return true
        }
    }
}
