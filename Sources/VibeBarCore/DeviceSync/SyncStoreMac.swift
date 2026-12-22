import Foundation

extension SyncStore {
    /// The Mac keeps its usage, session and transcript indexes in the sync
    /// database, beside the records they are projected from.
    static let macExtras = Extras(
        prepare: { db in
            try prepareUsageIndex(db)
            try db.exec(sessionIndexSchema)
            try db.exec(transcriptIndexSchema)
        },
        leave: """
                DELETE FROM usage_index_heads;
                DELETE FROM remote_session_heads;
                DELETE FROM remote_sessions;
                DELETE FROM remote_transcript_heads;
                DELETE FROM remote_transcripts;
                DELETE FROM usage_remote_events;
                DELETE FROM usage_remote_slots;
                DELETE FROM usage_legacy;
                DELETE FROM usage_coverage;
                DELETE FROM usage_cost_days;
                DELETE FROM usage_cost_coverage;
                DELETE FROM usage_token_days;
                DELETE FROM usage_token_coverage;
                DELETE FROM usage_local_ids;
                DELETE FROM usage_replacements;
                """,
        rereadIndexes: ["usage": "usage_index_heads", SyncSession.collection: "remote_session_heads"]
    )

    public init(homeDirectory: String = RealHomeDirectory.path) {
        self.init(directory: VibeBarLocalStore.baseDirectory(homeDirectory: homeDirectory)
                    .appendingPathComponent("sync", isDirectory: true),
                  extras: Self.macExtras, disabled: { DemoMode.isEnabled })
    }
}
