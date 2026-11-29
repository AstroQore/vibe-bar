import XCTest
import SQLite3
@testable import VibeBarCore

/// The usage ledger replaces every local harness's rows per source (Claude
/// and Cursor excepted): a source re-read with different content replaces
/// the rows it produced before instead of adding to them.
final class SourceReplacementTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_762_339_200)

    private func batch(
        _ tool: ToolType, path: String, size: Int64, sourceKey: String? = nil,
        retainedSince: Date? = nil, _ events: [CostUsageScanCache.ParsedEvent]
    ) -> UsageEventFileBatch {
        UsageEventFileBatch(
            tool: tool, filePath: path, mtime: Date(timeIntervalSince1970: 1_700_000_000), size: size,
            events: events.map { UsageLedgerFixtures.priced($0) },
            sourceKey: sourceKey, retainedSince: retainedSince
        )
    }

    private func event(
        _ date: Date, input: Int, model: String = "m", messageId: String? = nil, sourceKey: String? = nil
    ) -> CostUsageScanCache.ParsedEvent {
        UsageLedgerFixtures.event(date: date, model: model, input: input, output: 0,
                                  messageId: messageId, sourceKey: sourceKey)
    }

    /// Each harness on source replacement: a re-read whose content changed
    /// leaves one row with the new numbers, not the old row beside it.
    func testEveryReplacedHarnessReplacesARereadSource() async throws {
        let at = now.addingTimeInterval(-3_600)
        let cases: [(ToolType, String, String?, String?)] = [
            (.grok, "/Users/example/.grok/sessions/c/s1/updates.jsonl", "grok-session", "turn-1"),
            (.antigravity, "/Users/example/.gemini/antigravity/conversations/c1.db", nil, nil),
            (.mistralVibe, "/Users/example/.vibe/logs/session/session_1/meta.json", "vibe-session", nil),
            (.muse, "/Users/example/.local/share/muse/sessions/2026/01/01/x/session.jsonl", nil, nil),
            (.devin, "/Users/example/.local/share/devin/cli/sessions.db", nil, nil),
            (.gemini, "/Users/example/.gemini/telemetry.log", nil, nil)
        ]
        for (tool, path, sourceKey, messageId) in cases {
            let (ledger, directory) = try UsageLedgerFixtures.makeLedger("Replace-\(tool.rawValue)")
            defer { try? FileManager.default.removeItem(at: directory) }
            // Devin's events name their session themselves.
            let eventSource = tool == .devin ? CostUsageScanner.devinSourceKey(sessionID: "s") : nil
            try await ledger.ingest(batch(tool, path: path, size: 100, sourceKey: sourceKey, [
                event(at, input: 1_000, messageId: messageId, sourceKey: eventSource)
            ]))
            // Grok's row is keyed by its turn id: a re-read with other
            // numbers updates the same row.
            try await ledger.ingest(batch(tool, path: path, size: 200, sourceKey: sourceKey, [
                event(at.addingTimeInterval(tool == .grok ? 0 : 5), input: 40, messageId: messageId, sourceKey: eventSource)
            ]))
            let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
            XCTAssertEqual(summary.requests, 1, "\(tool)")
            XCTAssertEqual(summary.realTotalTokens, 40, "\(tool)")
        }
    }

    /// A source's replacement never reaches another source of the same tool,
    /// another tool's rows under the same key, the rows before the retention
    /// cutoff, or Claude's rows.
    func testReplacementIsScopedToItsSource() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("ReplaceScope")
        defer { try? FileManager.default.removeItem(at: directory) }
        let at = now.addingTimeInterval(-3_600)
        let telemetry = "/Users/example/.gemini/telemetry.log"
        let chat = "/Users/example/.gemini/tmp/p/chats/session-1.json"
        try await ledger.ingest(batch(.gemini, path: telemetry, size: 1, [event(at, input: 11)]))
        try await ledger.ingest(batch(.gemini, path: chat, size: 1, [event(at, input: 22)]))
        try await ledger.ingest(batch(.mistralVibe, path: "/v/a/meta.json", size: 1, sourceKey: "shared", [event(at, input: 33)]))
        try await ledger.ingest(batch(.grok, path: "/g/a/updates.jsonl", size: 1, sourceKey: "shared", [
            event(at, input: 44, messageId: "t")
        ]))
        try await ledger.ingest(UsageLedgerFixtures.batch(
            tool: .claude, path: "/Users/example/.claude/projects/p/s.jsonl", size: 1,
            events: [UsageLedgerFixtures.priced(UsageLedgerFixtures.event(
                date: at, input: 55, output: 0, sessionId: "s", messageId: "m", requestId: "r", sourceKey: "shared"
            ))]
        ))
        // An old row of the chat source that the scanner no longer emits
        // only because it is past retention.
        try await ledger.ingest(batch(.gemini, path: chat, size: 2, [
            event(now.addingTimeInterval(-20 * 86_400), input: 66), event(at, input: 22)
        ]))

        // The chat file is re-read empty within a 10-day retention window,
        // and the Vibe session re-read with other numbers.
        try await ledger.ingest(batch(.gemini, path: chat, size: 3,
                                      retainedSince: now.addingTimeInterval(-10 * 86_400), []))
        try await ledger.ingest(batch(.mistralVibe, path: "/v/a/meta.json", size: 2, sourceKey: "shared", [
            event(at.addingTimeInterval(9), input: 3)
        ]))

        let rows = try ledgerRows(directory, "SELECT tool, fresh_input FROM usage_events ORDER BY tool, fresh_input")
        XCTAssertEqual(rows, [
            ["claude", "55"], ["gemini", "11"], ["gemini", "66"], ["grok", "44"], ["mistralVibe", "3"]
        ])
    }

    /// Rows a re-read still produces keep their ids; only the changed one
    /// is replaced.
    func testUnchangedRowsKeepTheirIds() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("ReplaceIds")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = "/Users/example/.local/share/muse/sessions/2026/01/01/x/session.jsonl"
        let first = event(now.addingTimeInterval(-7_200), input: 100)
        try await ledger.ingest(batch(.muse, path: path, size: 1, [first, event(now.addingTimeInterval(-3_600), input: 200)]))
        let before = try ledgerRows(directory, "SELECT id FROM usage_events WHERE fresh_input = 100")
        try await ledger.ingest(batch(.muse, path: path, size: 2, [first, event(now.addingTimeInterval(-3_600), input: 250)]))
        XCTAssertEqual(try ledgerRows(directory, "SELECT id FROM usage_events WHERE fresh_input = 100"), before)
        XCTAssertEqual(try ledgerRows(directory, "SELECT fresh_input FROM usage_events ORDER BY fresh_input"), [["100"], ["250"]])
    }

    /// The replacement lookup uses the partial source index.
    func testSourceLookupIsIndexed() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("ReplaceIndex")
        defer { try? FileManager.default.removeItem(at: directory) }
        try await ledger.ingest(batch(.muse, path: "/m/session.jsonl", size: 1, [event(now, input: 1)]))
        let plan = try ledgerRows(
            directory,
            "EXPLAIN QUERY PLAN SELECT id, dedupe_key, day, ts FROM usage_events WHERE tool = 'muse' AND source_key = 'k'"
        )
        XCTAssertTrue(plan.flatMap { $0 }.contains { $0.contains("usage_events_source_idx") }, "\(plan)")
    }

    // MARK: - One-time migrations

    /// The Grok, Mistral Vibe and AntiGravity migrations drop their rows
    /// that predate `source_key` with their fingerprints; Muse, Devin and
    /// Gemini only lose fingerprints. Claude and Codex rows stay. Each runs
    /// exactly once.
    func testReingestMigrationsRunExactlyOncePerTool() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("ReingestOnce")
        defer { try? FileManager.default.removeItem(at: directory) }
        let at = now.addingTimeInterval(-3_600)
        for (tool, input) in [(ToolType.grok, 1), (.mistralVibe, 2), (.antigravity, 3), (.muse, 4), (.devin, 5), (.gemini, 6), (.codex, 7)] {
            try await ledger.ingest(batch(tool, path: "/x/\(tool.rawValue)", size: 1, [event(at, input: input)]))
        }
        try await ledger.ingest(UsageLedgerFixtures.batch(
            tool: .claude, path: "/Users/example/.claude/projects/p/s.jsonl", size: 1,
            events: [UsageLedgerFixtures.priced(UsageLedgerFixtures.event(
                date: at, input: 8, output: 0, sessionId: "s", messageId: "m", requestId: "r", sourceKey: "c"
            ))]
        ))
        // Rewind to the shape before this release (Codex already migrated).
        try execute(directory, """
            UPDATE usage_events SET source_key = NULL WHERE tool NOT IN ('claude', 'codex');
            DELETE FROM ledger_meta WHERE key IN (
                '\(UsageEventLedger.grokTurnUsageReingestKey)',
                '\(UsageEventLedger.mistralVibeSessionReingestKey)',
                '\(UsageEventLedger.antigravityFieldsReingestKey)',
                '\(UsageEventLedger.sourceKeyBackfillKey):muse',
                '\(UsageEventLedger.sourceKeyBackfillKey):devin',
                '\(UsageEventLedger.sourceKeyBackfillKey):gemini');
            """)
        let url = directory.appendingPathComponent("usage_events.sqlite3")
        let upgraded = try UsageEventLedger(url: url)
        try await upgraded.runReingestMigrationsIfNeeded()
        XCTAssertEqual(
            try ledgerRows(directory, "SELECT tool FROM usage_events ORDER BY tool"),
            [["claude"], ["codex"], ["devin"], ["gemini"], ["muse"]]
        )
        XCTAssertEqual(
            try ledgerRows(directory, "SELECT tool FROM ingested_files ORDER BY tool"),
            [["claude"], ["codex"]]
        )

        // Re-ingested: the unchanged Muse row adopts its source, in place.
        try await upgraded.ingest(batch(.muse, path: "/x/muse", size: 1, [event(at, input: 4)]))
        XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM usage_events WHERE tool = 'muse' AND source_key IS NOT NULL"), [["1"]])

        // Marked: a later open drops nothing.
        try execute(directory, "UPDATE usage_events SET source_key = NULL WHERE tool = 'muse'")
        let third = try UsageEventLedger(url: url)
        try await third.runReingestMigrationsIfNeeded()
        XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM usage_events"), [["5"]])
        XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM ingested_files"), [["3"]])
    }

    // MARK: - Rollup rebuild

    /// A Grok ledger with rollups from the old reader: the upgrade marks
    /// them for a rebuild. Until a complete pass, Grok's detail is not
    /// folded and its rollups stand; then each day the logs still cover is
    /// replaced by the re-read, a day no log covers keeps its rollup, and
    /// no other tool is touched. Finishing twice changes nothing.
    func testGrokRollupsAreRebuiltFromTheLogsAfterACompletePass() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("GrokRebuild")
        defer { try? FileManager.default.removeItem(at: directory) }
        let covered = now.addingTimeInterval(-60 * 86_400)
        let uncovered = now.addingTimeInterval(-50 * 86_400)
        let path = "/Users/example/.grok/sessions/c/s1/updates.jsonl"
        try await ledger.ingest(batch(.grok, path: path, size: 1, [
            event(covered, input: 400_000), event(uncovered, input: 300_000)
        ]))
        try await ledger.ingest(batch(.codex, path: "/c/rollout.jsonl", size: 1, [event(covered, input: 7)]))
        try await ledger.rollupAndPrune(now: now, detailDays: 30, retentionDays: 365)
        try execute(directory, """
            UPDATE usage_events SET source_key = NULL WHERE tool = 'grok';
            DELETE FROM ledger_meta WHERE key = '\(UsageEventLedger.grokTurnUsageReingestKey)';
            """)
        let url = directory.appendingPathComponent("usage_events.sqlite3")
        let upgraded = try UsageEventLedger(url: url)
        try await upgraded.runReingestMigrationsIfNeeded()
        let pending = try await upgraded.isRollupRebuildPending(.grok)
        XCTAssertTrue(pending)

        // The re-read: the covered day, now right, plus a recent turn.
        let recent = now.addingTimeInterval(-3_600)
        try await upgraded.ingest(batch(.grok, path: path, size: 2, sourceKey: "grok-s1", [
            event(covered, input: 1_000, messageId: "t1"), event(recent, input: 50, messageId: "t2")
        ]))
        // Nothing is folded or replaced while the pass is incomplete.
        try await upgraded.rollupAndPrune(now: now.addingTimeInterval(40 * 86_400), detailDays: 30, retentionDays: 365)
        await upgraded.scanPassFinished(tool: .grok, complete: false)
        XCTAssertEqual(
            try ledgerRows(directory, "SELECT fresh_input FROM usage_daily_rollups WHERE tool = 'grok' ORDER BY day"),
            [["400000"], ["300000"]]
        )
        XCTAssertEqual(try ledgerRows(directory, "SELECT fresh_input FROM usage_events WHERE tool = 'grok'"), [["50"]])

        await upgraded.scanPassFinished(tool: .grok, complete: true)
        XCTAssertEqual(
            try ledgerRows(directory, "SELECT fresh_input, requests FROM usage_daily_rollups WHERE tool = 'grok' ORDER BY day"),
            [["1000", "1"], ["300000", "1"]]
        )
        XCTAssertEqual(try ledgerRows(directory, "SELECT fresh_input FROM usage_daily_rollups WHERE tool = 'codex'"), [["7"]])
        let stillPending = try await upgraded.isRollupRebuildPending(.grok)
        XCTAssertFalse(stillPending)
        XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM usage_rollup_rebuild"), [["0"]])

        await upgraded.scanPassFinished(tool: .grok, complete: true)
        XCTAssertEqual(
            try ledgerRows(directory, "SELECT fresh_input FROM usage_daily_rollups WHERE tool = 'grok' ORDER BY day"),
            [["1000"], ["300000"]]
        )
    }

    /// A pass in which one of the tool's batches failed to ingest does not
    /// finish the rebuild, even when the scanner calls it complete.
    func testFailedIngestKeepsTheRebuildPending() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("GrokRebuildFailure")
        defer { try? FileManager.default.removeItem(at: directory) }
        try await ledger.ingest(batch(.grok, path: "/g/1", size: 1, [event(now.addingTimeInterval(-60 * 86_400), input: 9)]))
        try await ledger.rollupAndPrune(now: now, detailDays: 30, retentionDays: 365)
        try execute(directory, "DELETE FROM ledger_meta WHERE key = '\(UsageEventLedger.grokTurnUsageReingestKey)'")
        let upgraded = try UsageEventLedger(url: directory.appendingPathComponent("usage_events.sqlite3"))
        try await upgraded.runReingestMigrationsIfNeeded()

        // A batch that cannot be written: another connection holds the
        // write lock past the busy timeout would take too long, so cancel
        // the ingesting task instead — `ingest` rolls back on cancellation.
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await upgraded.consume(batch(.grok, path: "/g/1", size: 2, [event(now, input: 1)]))
        }
        await task.value
        await upgraded.scanPassFinished(tool: .grok, complete: true)
        let pending = try await upgraded.isRollupRebuildPending(.grok)
        XCTAssertTrue(pending)
    }

    // MARK: - Mistral Vibe end to end

    /// A session that grows across midnight between two scans has one row,
    /// dated at its start, and the cost history counts it on one day once.
    func testGrowingVibeSessionIsOneRowAndOneDay() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarVibeGrow-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent(".vibe/logs/session/session_20251104_230000_aaaa1111", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let scanNow = Date(timeIntervalSince1970: 1_762_387_200) // 2025-11-06T00:00:00Z
        func write(end: String, prompt: Int, completion: Int) throws {
            let meta: [String: Any] = [
                "session_id": "aaaa1111-0000",
                "start_time": "2025-11-04T23:00:00+00:00",
                "end_time": end,
                "config": ["active_model": "devstral", "models": ["devstral": ["name": "devstral-medium-latest"]]],
                "stats": ["session_prompt_tokens": prompt, "session_cached_tokens": 0, "session_completion_tokens": completion]
            ]
            try JSONSerialization.data(withJSONObject: meta).write(to: dir.appendingPathComponent("meta.json"))
        }
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("VibeGrow")
        defer { try? FileManager.default.removeItem(at: directory) }
        let historyDirectory = directory.appendingPathComponent("history", isDirectory: true)
        try FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
        let history = CostHistoryStore(fileURL: historyDirectory.appendingPathComponent("cost_history.json"))
        let unlimited = CostDataSettings.unlimitedRetentionDays

        try write(end: "2025-11-04T23:30:00+00:00", prompt: 1_000, completion: 100)
        let first = await CostUsageScanner.scanPass(tool: .mistralVibe, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        _ = await history.mergeAndAugment(try XCTUnwrap(first.snapshot), retentionDays: unlimited, isComplete: first.isComplete)
        // Later the same session, resumed past midnight, has grown.
        try write(end: "2025-11-05T01:00:00+00:00", prompt: 5_000, completion: 500)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: dir.appendingPathComponent("meta.json").path
        )
        let second = await CostUsageScanner.scanPass(tool: .mistralVibe, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        XCTAssertTrue(second.isComplete)
        _ = await history.mergeAndAugment(try XCTUnwrap(second.snapshot), retentionDays: unlimited, isComplete: second.isComplete)

        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: scanNow))
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.realTotalTokens, 5_500)
        let days = await history.history(for: .mistralVibe, days: nil, retentionDays: unlimited).days
        XCTAssertEqual(days.map(\.totalTokens), [5_500], "one day, the final totals, never 1_100 + 5_500")
    }

    // MARK: - Helpers

    private func ledgerRows(_ directory: URL, _ sql: String) throws -> [[String]] {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("usage_events.sqlite3").path, &db), SQLITE_OK)
        let handle = try XCTUnwrap(db)
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle, sql, -1, &statement, nil), SQLITE_OK, sql)
        let query = try XCTUnwrap(statement)
        defer { sqlite3_finalize(query) }
        var rows: [[String]] = []
        while sqlite3_step(query) == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(query)).map { column in
                sqlite3_column_text(query, column).map { String(cString: $0) } ?? "NULL"
            })
        }
        return rows
    }

    private func execute(_ directory: URL, _ sql: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("usage_events.sqlite3").path, &db), SQLITE_OK)
        let handle = try XCTUnwrap(db)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
    }
}
