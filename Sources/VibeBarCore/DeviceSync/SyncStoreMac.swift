import Foundation

extension SyncStore {
    /// The Mac keeps its usage, session and transcript indexes in the sync
    /// database, beside the records they are projected from.
    static let macExtras = Extras(
        prepare: { db in
            try prepareUsageIndex(db)
            try prepareLegacyTrust(db)
            try db.exec(legacyUsageJournalSchema)
            try db.exec("""
                CREATE TRIGGER IF NOT EXISTS usage_legacy_decode_revision
                AFTER DELETE ON usage_index_heads BEGIN
                    DELETE FROM usage_legacy_index_heads WHERE owner=OLD.owner AND collection='usage';
                END;
                """)
            try db.exec(sessionIndexSchema)
            try db.exec(transcriptIndexSchema)
        },
        leave: """
                DELETE FROM usage_index_heads;
                DELETE FROM usage_legacy_index_heads;
                DELETE FROM usage_legacy_journal;
                DELETE FROM usage_legacy_journal_plan;
                DELETE FROM usage_legacy_facts;
                DELETE FROM usage_legacy_rejected_parts;
                DELETE FROM usage_legacy_coverage;
                DELETE FROM usage_legacy_trusted;
                DELETE FROM usage_legacy_trusted_facts;
                DELETE FROM usage_summary_subjects;
                DELETE FROM usage_summary_handoffs;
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
                DELETE FROM usage_cursor_utc;
                DELETE FROM usage_token_days;
                DELETE FROM usage_token_coverage;
                DELETE FROM usage_local_ids;
                DELETE FROM usage_replacements;
                DELETE FROM usage_writer_bounds;
                """,
        rereadIndexes: ["usage": "usage_index_heads", SyncCollection.usageSummary: "usage_legacy_index_heads",
                        SyncSession.collection: "remote_session_heads"],
        claimReplay: { store, evidence in
            #if DEBUG
            return try store.matchesPersistedAuthorityClaim(evidence)
            #else
            return false
            #endif
        }
    )

    public init(homeDirectory: String = RealHomeDirectory.path) {
        self.init(directory: VibeBarLocalStore.baseDirectory(homeDirectory: homeDirectory)
                    .appendingPathComponent("sync", isDirectory: true),
                  extras: Self.macExtras, disabled: { DemoMode.isEnabled })
    }
}
