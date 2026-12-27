import XCTest
import SQLite3
@testable import VibeBarCore

/// The usage ledger replaces every local harness's rows per source (Claude
/// and Cursor excepted): a source re-read with different content replaces
/// the rows it produced before instead of adding to them.
final class SourceReplacementTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_762_339_200)
    /// 2026-12-01: Grok days well after the Cursor-under-Grok window
    /// (`UsageEventLedger.cursorUnderGrokLastFoldedDay`).
    private let afterCursorEra = Date(timeIntervalSince1970: 1_796_083_200)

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
        let covered = afterCursorEra.addingTimeInterval(-60 * 86_400)
        let uncovered = afterCursorEra.addingTimeInterval(-50 * 86_400)
        let path = "/Users/example/.grok/sessions/c/s1/updates.jsonl"
        try await ledger.ingest(batch(.grok, path: path, size: 1, [
            event(covered, input: 400_000, model: "grok-build"), event(uncovered, input: 300_000, model: "grok-build")
        ]))
        try await ledger.ingest(batch(.codex, path: "/c/rollout.jsonl", size: 1, [event(covered, input: 7)]))
        try await ledger.rollupAndPrune(now: afterCursorEra, detailDays: 30, retentionDays: 365)
        try execute(directory, """
            UPDATE usage_events SET source_key = NULL WHERE tool = 'grok';
            DELETE FROM ledger_meta WHERE key = '\(UsageEventLedger.grokTurnUsageReingestKey)';
            """)
        let url = directory.appendingPathComponent("usage_events.sqlite3")
        let upgraded = try UsageEventLedger(url: url)
        try await upgraded.runReingestMigrationsIfNeeded()
        let pending = try await upgraded.isRollupRebuildPending(.grok)
        XCTAssertTrue(pending)

        // The re-read: the covered day, afterCursorEra right, plus a recent turn.
        let recent = afterCursorEra.addingTimeInterval(-3_600)
        try await upgraded.ingest(batch(.grok, path: path, size: 2, sourceKey: "grok-s1", [
            event(covered, input: 1_000, model: "grok-build", messageId: "t1"),
            event(recent, input: 50, model: "grok-build", messageId: "t2")
        ]))
        // Nothing is folded or replaced while the pass is incomplete.
        try await upgraded.rollupAndPrune(now: afterCursorEra.addingTimeInterval(40 * 86_400), detailDays: 30, retentionDays: 365)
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

        // Simulate the old detail floor surviving migration. Only the
        // rebuilt day has a share; the other must keep its opaque total.
        try execute(directory, "INSERT OR REPLACE INTO ledger_meta(key,value) VALUES('grok_share_floor','2099-01-01')")
        for size in 3...4 {
            try await upgraded.ingest(batch(.grok, path: path, size: Int64(size), sourceKey: "grok-s1", [
                event(covered, input: 1_200, model: "grok-build", messageId: "t1"),
                event(uncovered, input: 80, model: "grok-build", messageId: "old"),
                event(recent, input: 60, model: "grok-build", messageId: "t2")
            ]))
            XCTAssertEqual(
                try ledgerRows(directory, "SELECT fresh_input FROM usage_daily_rollups WHERE tool = 'grok' ORDER BY day"),
                [["1200"], ["300000"]]
            )
        }
    }

    func testGrokRebuildPublishesOnlyCommittedCLIIdentities() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("GrokTurnRebuild")
        defer { try? FileManager.default.removeItem(at: directory) }
        let day = afterCursorEra.addingTimeInterval(-60 * 86_400)
        let path = "/synthetic/desktop/usage.json"
        try await ledger.ingest(batch(.grok, path: path, size: 1, [
            event(day, input: 500, model: "grok-build")
        ]))
        try await ledger.rollupAndPrune(now: afterCursorEra, detailDays: 30, retentionDays: 365)
        try execute(directory, "DELETE FROM ledger_meta WHERE key = '\(UsageEventLedger.grokTurnUsageReingestKey)'")
        let upgraded = try UsageEventLedger(url: directory.appendingPathComponent("usage_events.sqlite3"))
        try await upgraded.runReingestMigrationsIfNeeded()
        for (size, id) in ["stale", "turn"].enumerated() {
            let turn = UsageLedgerFixtures.event(date: day, model: "grok-build", input: 60, output: 0,
                                                 sessionId: "desktop", messageId: id)
            try await upgraded.ingest(batch(.grok, path: path, size: Int64(size + 2), sourceKey: "owner", [turn]))
            await upgraded.scanPassFinished(tool: .grok, complete: false)
            XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM grok_cli_turns"), [["0"]])
        }
        await upgraded.scanPassFinished(tool: .grok, complete: true)
        XCTAssertEqual(try ledgerRows(directory, "SELECT source, owner FROM grok_cli_turns"),
                       [[GrokDesktopTurn.source("desktop", "turn"), "owner"]])
        XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM grok_rebuild_turns"), [["0"]])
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

    // MARK: - Rebuild scope

    private func dayKey(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// A ledger with old rollups and a pending rebuild for `tool`, as the
    /// upgrade leaves it.
    private func pendingRebuildLedger(
        _ label: String, tool: ToolType, floor: Date,
        rollups: [(day: Date, tool: String, harness: String, model: String, input: Int)]
    ) async throws -> (UsageEventLedger, URL) {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger(label)
        try await ledger.runReingestMigrationsIfNeeded()
        var sql = """
            INSERT INTO ledger_meta(key, value) VALUES('detail_floor_day:\(tool.rawValue)', '\(dayKey(floor))');
            INSERT INTO ledger_meta(key, value) VALUES('\(UsageEventLedger.rollupRebuildPendingPrefix)\(tool.rawValue)', '1');
            """
        for row in rollups {
            sql += """
                INSERT INTO usage_daily_rollups(day, tool, harness, model, requests, fresh_input)
                VALUES('\(dayKey(row.day))', '\(row.tool)', '\(row.harness)', '\(row.model)', 1, \(row.input));
                """
        }
        try execute(directory, sql)
        return (ledger, directory)
    }

    func testCloudSourcePreviewFloorMigration() async throws {
        for (local, removed) in [(false, false), (false, true), (true, false), (true, true)] {
            let (_, directory) = try UsageLedgerFixtures.makeLedger("CloudPreview")
            defer { try? FileManager.default.removeItem(at: directory) }
            try execute(directory, """
                INSERT INTO ledger_meta VALUES('detail_floor_day:cursor','2026-10-31');
                INSERT INTO cursor_cloud_ids VALUES('cloud','2026-10-01','cursor-cloud-v1-cursor-2026-10-01');
                INSERT INTO usage_daily_rollups(day,tool,harness,model,requests)
                VALUES('2026-10-01','cursor','grokBuild','grok-test',1);
                """)
            if removed {
                try execute(directory, """
                    INSERT INTO ledger_meta VALUES('cloud:fixture','1,2');
                    DELETE FROM cursor_cloud_ids;
                    DELETE FROM usage_daily_rollups;
                    """)
            }
            if local {
                try execute(directory, """
                    INSERT INTO usage_daily_rollups(day,tool,harness,model,requests)
                    VALUES('2026-10-02','cursor','cursor','local',1);
                    """)
            }
            let ledger = try UsageEventLedger(url: directory.appendingPathComponent("usage_events.sqlite3"))
            let floor = try await ledger.detailFloorDay(for: .cursor)
            XCTAssertEqual(floor, local ? "2026-10-31" : nil)
            XCTAssertEqual(try ledgerRows(directory, """
                SELECT value FROM ledger_meta WHERE key='detail_floor_day:cursor_cloud'
                """), [["2026-10-31"]])
        }
    }

    func testCloudSourceEmptyPruneAndRebuildMargin() async throws {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        for (desktop, superseded) in [(false, false), (true, false), (true, true)] {
            let (ledger, directory) = try await pendingRebuildLedger(
                "CloudMargin", tool: .grok, floor: now, rollups: []
            )
            defer { try? FileManager.default.removeItem(at: directory) }
            try await ledger.rollupAndPrune(now: now.addingTimeInterval(40 * 86400), retentionDays: 0)
            let window = try await ledger.cloudWindow(account: "one", now: now, retentionDays: 90)
            let range = try XCTUnwrap(window.ranges.first)
            let events = try [1, 2, 3].map { offset in
                let data = Data(CursorCostUsageFetcherTests.billingRow(
                    "editor-\(offset)", "cursor", at: 1_900_000_000 - offset * 86400
                ).utf8)
                let row = try JSONDecoder().decode(CursorBillingItemsPage.Item.self, from: data)
                return try XCTUnwrap(CursorCloudEvent(row, account: window.account, range: range, clock: .init()))
            }
            let added = try await ledger.commitCloud(events, window: window)
            XCTAssertEqual(added, 3)
            XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM usage_events"), [["0"]])
            let source = desktop ? "grok-desktop-v1-fixture" : "grok-s1"
            var local = batch(.grok, path: "/g/s1/updates.jsonl", size: 1, sourceKey: source, [
                event(events[1].date, input: 20, model: "grok-build", messageId: "t1", sourceKey: source)
            ])
            local.desktopQueue = desktop
            if superseded { local.supersededSources = [source] }
            try await ledger.ingest(local)
            await ledger.scanPassFinished(tool: .grok, complete: true)
            let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
            XCTAssertEqual(summary.freshInput, superseded ? 0 : (desktop ? 20 : 22))
            XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM cursor_cloud_ids"), [[desktop ? "0" : "2"]])
        }
    }

    func testCloudSourceRebuild() async throws {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let at = now.addingTimeInterval(-100)
        let (ledger, directory) = try await pendingRebuildLedger("CloudRebuild", tool: .grok, floor: now, rollups: [])
        defer { try? FileManager.default.removeItem(at: directory) }
        let window = try await ledger.cloudWindow(account: "one", now: now, retentionDays: 90)
        let range = try XCTUnwrap(window.ranges.first)
        let events = try ["cursor", "grok-chat"].map { product in
            let data = Data(CursorCostUsageFetcherTests.billingRow(product, product).utf8)
            let row = try JSONDecoder().decode(CursorBillingItemsPage.Item.self, from: data)
            return try XCTUnwrap(CursorCloudEvent(row, account: window.account, range: range, clock: .init()))
        }
        _ = try await ledger.commitCloud(events, window: window)
        try await ledger.rollupAndPrune(now: now.addingTimeInterval(40 * 86400), retentionDays: 0)
        try await ledger.ingest(batch(.grok, path: "/g/s1/updates.jsonl", size: 1, sourceKey: "grok-s1", [
            event(at, input: 20, model: "grok-build", messageId: "t1")
        ]))
        await ledger.scanPassFinished(tool: .grok, complete: false)
        let filter = UsageLedgerFixtures.wideFilter(around: now)
        let pending = try await ledger.summary(filter)
        XCTAssertEqual(pending.freshInput, 2)
        await ledger.scanPassFinished(tool: .grok, complete: true)
        let published = try await ledger.summary(filter)
        XCTAssertEqual(published.freshInput, 21)
        XCTAssertEqual(published.requests, 2)
    }

    /// Cursor and Grok Bot history folded under `tool = 'grok'` is not Grok
    /// Build's to rebuild: a rebuild replaces only Grok Build's own-harness
    /// rows, and leaves a whole day alone when its Grok Build rows hold a
    /// model Grok Build never reports (Cursor rows folded before the harness
    /// dimension existed).
    func testGrokRebuildNeverDeletesAnotherSourcesHistory() async throws {
        let mixed = afterCursorEra.addingTimeInterval(-60 * 86_400)
        let pure = afterCursorEra.addingTimeInterval(-50 * 86_400)
        let (ledger, directory) = try await pendingRebuildLedger(
            "GrokRebuildScope", tool: .grok, floor: afterCursorEra.addingTimeInterval(-31 * 86_400),
            rollups: [
                (mixed, "grok", "grokBuild", "grok-build", 900),
                (mixed, "grok", "grokBuild", "claude-4-sonnet", 800),   // Cursor, pre-harness
                (pure, "grok", "grokBuild", "grok-build", 700),
                (pure, "grok", "cursor", "grok-code-fast-1", 600),       // Cursor, harness-stamped
                (pure, "grok", "grokBot", "grok-bot", 500),
            ]
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        try await ledger.ingest(batch(.grok, path: "/g/s1/updates.jsonl", size: 1, sourceKey: "grok-s1", [
            event(mixed, input: 10, model: "grok-build", messageId: "t1"),
            event(pure, input: 20, model: "grok-build", messageId: "t2")
        ]))
        await ledger.scanPassFinished(tool: .grok, complete: true)

        let rows = try ledgerRows(directory, """
            SELECT day, harness, model, fresh_input FROM usage_daily_rollups WHERE tool = 'grok' ORDER BY day, harness, model
            """)
        XCTAssertEqual(rows, [
            [dayKey(mixed), "grokBuild", "claude-4-sonnet", "800"],
            [dayKey(mixed), "grokBuild", "grok-build", "900"],
            [dayKey(pure), "cursor", "grok-code-fast-1", "600"],
            [dayKey(pure), "grokBot", "grok-bot", "500"],
            [dayKey(pure), "grokBuild", "grok-build", "20"]
        ])
        let pending = try await ledger.isRollupRebuildPending(.grok)
        XCTAssertFalse(pending)
    }

    /// A Mistral Vibe session that crossed midnight was folded on its end
    /// day; corrected, it is dated at its start. The rebuild knows the days
    /// the session spans, so the end day — covered, now empty — loses its
    /// old total instead of keeping it beside the start day's.
    func testMistralRebuildClearsACoveredDayLeftEmpty() async throws {
        let start = now.addingTimeInterval(-61 * 86_400)
        let end = now.addingTimeInterval(-60 * 86_400)
        let untouched = now.addingTimeInterval(-70 * 86_400)
        let (ledger, directory) = try await pendingRebuildLedger(
            "MistralRebuildScope", tool: .mistralVibe, floor: now.addingTimeInterval(-31 * 86_400),
            rollups: [
                (end, "mistralVibe", "mistralVibe", "devstral", 5_500),
                (untouched, "mistralVibe", "mistralVibe", "devstral", 1_100)
            ]
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        try await ledger.ingest(UsageEventFileBatch(
            tool: .mistralVibe, filePath: "/v/session_1/meta.json", mtime: end, size: 1,
            events: [UsageLedgerFixtures.priced(event(start, input: 5_500, model: "devstral"))],
            sourceKey: "vibe-session-1"
        ))
        await ledger.scanPassFinished(tool: .mistralVibe, complete: true)

        XCTAssertEqual(
            try ledgerRows(directory, "SELECT day, fresh_input FROM usage_daily_rollups WHERE tool = 'mistralVibe' ORDER BY day"),
            [[dayKey(untouched), "1100"], [dayKey(start), "5500"]]
        )
    }

    /// One database, a session per source: a session deleted from Devin's
    /// database keeps its rows, exactly as a deleted log file of any other
    /// harness does — no batch speaks for a source that is gone. Sessions
    /// still in the database are replaced as usual.
    func testDevinSessionGoneFromTheDatabaseKeepsItsRowsLikeADeletedFile() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("DevinGone")
        defer { try? FileManager.default.removeItem(at: directory) }
        let at = now.addingTimeInterval(-3_600)
        let path = "/Users/example/.local/share/devin/cli/sessions.db"
        let a = CostUsageScanner.devinSourceKey(sessionID: "a")
        let b = CostUsageScanner.devinSourceKey(sessionID: "b")
        try await ledger.ingest(batch(.devin, path: path, size: 1, [
            event(at, input: 100, sourceKey: a), event(at, input: 200, sourceKey: b)
        ]))
        try await ledger.ingest(batch(.devin, path: path, size: 2, [
            event(at.addingTimeInterval(5), input: 150, sourceKey: a)
        ]))
        XCTAssertEqual(
            try ledgerRows(directory, "SELECT fresh_input FROM usage_events WHERE tool = 'devin' ORDER BY fresh_input"),
            [["150"], ["200"]]
        )
    }

    private func noon(_ day: String) -> Date {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: day + " 12:00")!
    }

    /// The Cursor-under-Grok window is a fixed stretch of 2026: recent
    /// Cursor rows on the ledger do not make every older Grok day
    /// ambiguous. A day after the window is rebuilt; a day inside it, which
    /// that build could have folded Cursor usage into, is kept.
    func testRecentCursorRowsDoNotBlockTheGrokRebuild() async throws {
        let inWindow = noon("2026-07-20")
        let afterWindow = noon("2026-09-10")
        let (ledger, directory) = try await pendingRebuildLedger(
            "GrokRebuildCursorWindow", tool: .grok, floor: noon("2026-10-01"),
            rollups: [
                (inWindow, "grok", "grokBuild", "grok-build", 4_000),
                (afterWindow, "grok", "grokBuild", "grok-build", 9_000)
            ]
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        // Recent Cursor dashboard rows, as any Cursor user's ledger has.
        try await ledger.ingest(UsageLedgerFixtures.batch(
            tool: .cursor, path: "cursor-dashboard://source", size: 1,
            events: [UsageLedgerFixtures.priced(UsageLedgerFixtures.event(
                date: noon("2026-10-20"), model: "gpt-5", input: 1, output: 0,
                sourceKey: "cursor-event-v1-synthetic", harness: .cursor
            ))]
        ))
        try await ledger.ingest(batch(.grok, path: "/g/s1/updates.jsonl", size: 1, sourceKey: "grok-s1", [
            event(inWindow, input: 40, model: "grok-build", messageId: "t1"),
            event(afterWindow, input: 90, model: "grok-build", messageId: "t2")
        ]))
        await ledger.scanPassFinished(tool: .grok, complete: true)

        XCTAssertEqual(
            try ledgerRows(directory, "SELECT day, fresh_input FROM usage_daily_rollups WHERE tool = 'grok' ORDER BY day"),
            [["2026-07-20", "4000"], ["2026-09-10", "90"]]
        )
        XCTAssertEqual(
            try ledgerRows(directory, "SELECT day FROM usage_source_rollups WHERE tool = 'grok'"),
            [["2026-09-10"]]
        )
        try await ledger.ingest(batch(.grok, path: "/g/s1/updates.jsonl", size: 2, sourceKey: "grok-s1", []))
        XCTAssertEqual(
            try ledgerRows(directory, "SELECT fresh_input FROM usage_daily_rollups WHERE tool = 'grok' AND day = '2026-07-20'"),
            [["4000"]]
        )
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
        let first = await CostUsageScanner.scan(tool: .mistralVibe, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        _ = await history.mergeAndAugment(try XCTUnwrap(first), retentionDays: unlimited)
        // Later the same session, resumed past midnight, has grown.
        try write(end: "2025-11-05T01:00:00+00:00", prompt: 5_000, completion: 500)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: dir.appendingPathComponent("meta.json").path
        )
        let second = await CostUsageScanner.scan(tool: .mistralVibe, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        XCTAssertEqual(second?.scanCoverage?.isComplete, true)
        _ = await history.mergeAndAugment(try XCTUnwrap(second), retentionDays: unlimited)

        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: scanNow))
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.realTotalTokens, 5_500)
        let days = await history.history(for: .mistralVibe, days: nil, retentionDays: unlimited).days
        XCTAssertEqual(days.map(\.totalTokens), [5_500], "one day, the final totals, never 1_100 + 5_500")
    }

    // MARK: - Sources that change after their day was folded

    /// A Mistral Vibe session dated at its start keeps growing after that
    /// day was folded into rollups. Its folded share is recorded, so each
    /// re-read moves the day's rollup to the session's new total — never
    /// freezing it, never adding the total twice.
    func testGrowingVibeSessionUpdatesItsFoldedDay() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("VibeFolded")
        defer { try? FileManager.default.removeItem(at: directory) }
        let start = now.addingTimeInterval(-40 * 86_400)
        func session(_ input: Int, size: Int64) -> UsageEventFileBatch {
            UsageEventFileBatch(
                tool: .mistralVibe, filePath: "/v/session_1/meta.json",
                mtime: Date(timeIntervalSince1970: 1_700_000_000), size: size,
                events: [UsageLedgerFixtures.priced(event(start, input: input, model: "devstral"), costUSD: 0.01)],
                sourceKey: "vibe-session-1"
            )
        }
        try await ledger.ingest(session(1_000, size: 1))
        try await ledger.ingest(batch(.mistralVibe, path: "/v/session_2/meta.json", size: 1,
                                      sourceKey: "vibe-session-2", [event(start, input: 7, model: "devstral")]))
        try await ledger.rollupAndPrune(now: now, detailDays: 30, retentionDays: 365)
        XCTAssertEqual(try ledgerRows(directory, "SELECT requests, fresh_input FROM usage_daily_rollups WHERE tool = 'mistralVibe'"),
                       [["2", "1007"]])

        try await ledger.ingest(session(5_000, size: 2))
        XCTAssertEqual(try ledgerRows(directory, "SELECT requests, fresh_input FROM usage_daily_rollups WHERE tool = 'mistralVibe'"),
                       [["2", "5007"]])
        // The same read again changes nothing.
        try await ledger.ingest(session(5_000, size: 3))
        XCTAssertEqual(try ledgerRows(directory, "SELECT requests, fresh_input FROM usage_daily_rollups WHERE tool = 'mistralVibe'"),
                       [["2", "5007"]])
    }

    func testFoldedSharesRespectScanCutoff() async throws {
        for tool in [ToolType.grok, .mistralVibe] {
            let (ledger, directory) = try UsageLedgerFixtures.makeLedger("FoldedCutoff")
            defer { try? FileManager.default.removeItem(at: directory) }
            let path = tool == .grok ? "/synthetic/session/usage.json" : "/synthetic/session/meta.json"
            let today = Calendar.current.startOfDay(for: afterCursorEra)
            let cutoff = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -29, to: today))
            let old = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: cutoff))
            let turn = UsageLedgerFixtures.event(date: old, model: "m", input: 70, output: 0,
                                                 sessionId: "session", messageId: "old")
            try await ledger.ingest(batch(tool, path: path, size: 1, [turn, event(cutoff, input: 30)]))
            try await ledger.rollupAndPrune(now: afterCursorEra, detailDays: 10, retentionDays: 365)
            XCTAssertEqual(try ledgerRows(directory, "SELECT SUM(fresh_input) FROM usage_daily_rollups"), [["100"]])
            try await ledger.ingest(batch(tool, path: path, size: 2, retainedSince: cutoff,
                                          [event(afterCursorEra, input: 10)]))
            for table in ["usage_daily_rollups", "usage_source_rollups"] {
                XCTAssertEqual(try ledgerRows(directory, "SELECT day, fresh_input FROM \(table)"),
                               [[dayKey(old), "70"]], tool.rawValue)
            }
            if tool == .grok {
                XCTAssertEqual(try ledgerRows(directory, "SELECT day FROM grok_cli_turns"), [[dayKey(old)]])
            }
        }
    }

    /// Two Devin sessions with an identical response in the same second:
    /// deleting the first from the database must not hand its stored row to
    /// the second, nor drop the second's row as "missing".
    func testDevinRowsAreKeyedBySessionNotPosition() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("DevinKeys")
        defer { try? FileManager.default.removeItem(at: directory) }
        let at = now.addingTimeInterval(-3_600)
        let path = "/Users/example/.local/share/devin/cli/sessions.db"
        let a = CostUsageScanner.devinSourceKey(sessionID: "a")
        let b = CostUsageScanner.devinSourceKey(sessionID: "b")
        try await ledger.ingest(batch(.devin, path: path, size: 1, [
            event(at, input: 100, messageId: "req-1", sourceKey: a),
            event(at, input: 100, messageId: "req-1", sourceKey: b)
        ]))
        try await ledger.ingest(batch(.devin, path: path, size: 2, [
            event(at, input: 100, messageId: "req-1", sourceKey: b)
        ]))
        XCTAssertEqual(
            try ledgerRows(directory, "SELECT source_key FROM usage_events WHERE tool = 'devin' ORDER BY source_key"),
            [a, b].sorted().map { [$0] }
        )
    }

    // MARK: - Helpers

    private func ledgerRows(_ directory: URL, _ sql: String) throws -> [[String]] {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("usage_events.sqlite3").path, &db), SQLITE_OK)
        let handle = try XCTUnwrap(db)
        defer { sqlite3_close(handle) }
        // The ledger's own connection may still hold the write lock for a
        // moment after an awaited call returns; wait for it instead of failing.
        sqlite3_busy_timeout(handle, 10_000)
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
        // The ledger's own connection may still hold the write lock for a
        // moment after an awaited call returns; wait for it instead of failing.
        sqlite3_busy_timeout(handle, 10_000)
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
    }
}
