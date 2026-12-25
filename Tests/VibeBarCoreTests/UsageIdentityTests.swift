import SQLite3
import XCTest
@testable import VibeBarCore

final class UsageIdentityTests: XCTestCase {
    private let seconds: Int64 = 1_780_000_000
    private let iso = "2026-05-28T20:26:40Z"
    private let session = "00000000-0000-4000-8000-000000000001"
    private let project = "/Users/example/project"
    private var now: Date { Date(timeIntervalSince1970: TimeInterval(seconds + 600)) }

    override func setUp() {
        PricingResolver.testOverride = PricingHardcoded.fallback
    }

    override func tearDown() {
        PricingResolver.testOverride = nil
    }

    func testLedgerTotalsMatchBaseline() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = directory.appendingPathComponent("home")
        try makeFixtures(home)
        let ledger = try UsageEventLedger(url: directory.appendingPathComponent("ledger.sqlite"))
        await scan(home, into: ledger)
        let filter = UsageLedgerFixtures.wideFilter(around: now)
        let summary = try await ledger.summary(filter)
        // Captured from af3d3c6 with these same fixtures and pinned prices.
        XCTAssertEqual(summary, UsageSummaryMetrics(
            requests: 12, unpricedRequests: 4, costMicros: 2_972,
            freshInput: 253, output: 184, cacheRead: 63, cacheCreation: 24, failedRequests: 1
        ))
        let rows = try await events(in: ledger)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.cacheCreation1h }, 10)

    }

    func testNativeIdentitiesSurviveCopiesToAnotherHome() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstHome = directory.appendingPathComponent("first")
        let secondHome = directory.appendingPathComponent("second")
        try makeFixtures(firstHome)
        try FileManager.default.copyItem(at: firstHome, to: secondHome)

        let firstURL = directory.appendingPathComponent("first.sqlite")
        let secondURL = directory.appendingPathComponent("second.sqlite")
        let firstLedger = try UsageEventLedger(url: firstURL)
        let secondLedger = try UsageEventLedger(url: secondURL)
        await scan(firstHome, into: firstLedger)
        await scan(secondHome, into: secondLedger)
        let first = try await events(in: firstLedger)
        let second = try await events(in: secondLedger)

        let expected: [Harness: UsageNativeIdentity] = [
            .codex: try XCTUnwrap(UsageNativeIdentity("response", "response-codex")),
            .chatgptWork: try XCTUnwrap(UsageNativeIdentity("response", "response-work")),
            .claudeCode: try XCTUnwrap(UsageNativeIdentity("message-request", "message-code", "request-code")),
            .claudeCowork: try XCTUnwrap(UsageNativeIdentity("message-request", "message-cowork", "request-cowork")),
            .grokBuild: try XCTUnwrap(UsageNativeIdentity("event-model", "grok-event", "grok-test")),
            .museCode: try XCTUnwrap(UsageNativeIdentity("stream-record", session, "muse-record")),
            .devin: try XCTUnwrap(UsageNativeIdentity("session-request", "devin-session", "devin-request")),
            .openCode: try XCTUnwrap(UsageNativeIdentity("session-reply", "ses_test", "msg_test")),
            .workBuddy: try XCTUnwrap(UsageNativeIdentity("session-reply", session, "workbuddy-reply")),
            .codeBuddy: try XCTUnwrap(UsageNativeIdentity("session-reply", session, "codebuddy-reply"))
        ]
        for rows in [first, second] {
            let identified = rows.filter { $0.nativeIdentity != nil }
            XCTAssertEqual(identified.count, expected.count)
            for row in identified {
                XCTAssertEqual(row.nativeIdentity, expected[row.harness])
                XCTAssertEqual(row.parserVersion, 2)
            }
            XCTAssertEqual(rows.filter { $0.harness == .grokBuild && $0.nativeIdentity == nil }.count, 2)
            let deepSeek = try XCTUnwrap(rows.first { $0.harness == .deepSeekHarness })
            XCTAssertNil(deepSeek.nativeIdentity)
        }
        XCTAssertEqual(first.first(where: { $0.harness == .codex })?.sessionId, "session-codex")
        let grok = try XCTUnwrap(first.first { $0.nativeIdentity == expected[.grokBuild] })
        XCTAssertEqual(grok.reportedCostMicros, 250)
        let claude = try XCTUnwrap(first.first { $0.harness == .claudeCode })
        XCTAssertEqual(claude.cacheCreation1h, 5)
        XCTAssertEqual(claude.projectPath, project)
        XCTAssertEqual(claude.serviceTier, "fast")
        XCTAssertEqual(claude.status, .succeeded)
        XCTAssertNil(claude.reportedCostMicros)
        let query = "SELECT dedupe_key FROM usage_events WHERE harness = 'codex'"
        XCTAssertNotEqual(try values(query, at: firstURL), try values(query, at: secondURL))
    }

    func testVersionFiveLedgerAndWarmCacheGainOnlyMetadata() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = directory.appendingPathComponent("home")
        let ledgerURL = directory.appendingPathComponent("ledger.sqlite")
        try makeFixtures(home)
        let oldDate = Date(timeIntervalSince1970: TimeInterval(seconds - 45 * 86_400))
        let oldPath = home.appendingPathComponent(".codex/sessions/folded.jsonl")
        var oldRecord = codexRecord("folded-response")
        oldRecord["timestamp"] = ISO8601DateFormatter().string(from: oldDate)
        try writeLines([oldRecord], to: oldPath)
        let original = try UsageEventLedger(url: ledgerURL)
        await scan(home, into: original)
        try await original.rollupAndPrune(now: now, retentionDays: 0)
        let wide = UsageQueryFilter(range: DateInterval(start: Calendar.current.startOfDay(for: oldDate), end: now))
        let baseline = try await original.summary(wide)
        XCTAssertEqual(baseline.requests, 13)

        let keys = "SELECT dedupe_key FROM usage_events ORDER BY id"
        let oldKeys = try values(keys, at: ledgerURL)
        let folded = "SELECT * FROM usage_daily_rollups ORDER BY day, tool, harness, model"
        let foldedBefore = try values(folded, at: ledgerURL)
        XCTAssertFalse(foldedBefore.isEmpty)

        // Restore the v5 table layout and the v9 cache payload before this
        // projection existed, keeping original file fingerprints intact.
        try sql("""
            ALTER TABLE usage_events DROP COLUMN native_identity;
            ALTER TABLE usage_events DROP COLUMN native_session_id;
            ALTER TABLE usage_events DROP COLUMN usage_parser_version;
            ALTER TABLE ingested_files DROP COLUMN usage_parser_version;
            """, at: ledgerURL)
        for tool: ToolType in [.codex, .claude, .grok, .muse, .devin, .noQuotaHarness] {
            let url = CostUsageScanCache.fileURL(homeDirectory: home.path, tool: tool)
            let legacyURL = CostUsageScanCache.legacyFileURL(homeDirectory: home.path, tool: tool)
            let data = try JSONEncoder().encode(CostUsageScanCache.load(homeDirectory: home.path, tool: tool))
            var cache = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var entries = try XCTUnwrap(cache["entries"] as? [String: [String: Any]])
            for key in Array(entries.keys) {
                entries[key]?.removeValue(forKey: "usageParserVersion")
                let oldEvents = (entries[key]?["events"] as? [[String: Any]])?.map { value in
                    var value = value
                    value.removeValue(forKey: "ni")
                    value.removeValue(forKey: "ns")
                    return value
                }
                entries[key]?["events"] = oldEvents
            }
            cache["entries"] = entries
            try FileManager.default.removeItem(at: url)
            try JSONSerialization.data(withJSONObject: cache).write(to: legacyURL, options: .atomic)
        }

        // Claude's cache already holds its ids, so its logs must not be read
        // again: unreadable text of the same size and date changes nothing.
        let transcripts = try XCTUnwrap(FileManager.default.enumerator(
            at: home.appendingPathComponent(".claude/projects"), includingPropertiesForKeys: nil
        )).compactMap { $0 as? URL }.filter { $0.pathExtension == "jsonl" }
        XCTAssertFalse(transcripts.isEmpty)
        for file in transcripts {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let size = try XCTUnwrap(attributes[.size] as? Int)
            try Data(repeating: UInt8(ascii: " "), count: size).write(to: file)
            try FileManager.default.setAttributes(
                [.modificationDate: try XCTUnwrap(attributes[.modificationDate] as? Date)], ofItemAtPath: file.path
            )
        }

        let migrated = try UsageEventLedger(url: ledgerURL)
        let preUpgrade = try await events(in: migrated)
        XCTAssertTrue(preUpgrade.allSatisfy { $0.nativeIdentity == nil && $0.parserVersion == 1 })
        let revision = await migrated.contentRevision()
        await scan(home, into: migrated)

        let postUpgrade = try await events(in: migrated)
        XCTAssertEqual(postUpgrade.filter { $0.nativeIdentity != nil }.count, 10)
        XCTAssertEqual(postUpgrade.count, preUpgrade.count)
        let migratedSummary = try await migrated.summary(wide)
        let migratedRevision = await migrated.contentRevision()
        XCTAssertEqual(migratedSummary, baseline)
        XCTAssertEqual(migratedRevision, revision)
        XCTAssertEqual(try values(keys, at: ledgerURL), oldKeys)
        XCTAssertEqual(try values(folded, at: ledgerURL), foldedBefore)

        let codexCache = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        let oldEntry = try XCTUnwrap(codexCache.entries.values.first { $0.events.first?.date == oldDate })
        XCTAssertNil(oldEntry.usageParserVersion)
        XCTAssertNil(oldEntry.events.first?.nativeIdentity)
    }

    func testCodexBackfillMatchesRetainedRowsWithoutChangingTheirKeys() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = directory.appendingPathComponent("home")
        let ledgerURL = directory.appendingPathComponent("ledger.sqlite")
        let ledger = try UsageEventLedger(url: ledgerURL)
        let oldDate = now.addingTimeInterval(-45 * 86_400)
        var old = codexRecord("old")
        old["timestamp"] = ISO8601DateFormatter().string(from: oldDate)
        var unique = codexRecord("unique")
        unique["payload"] = ["response_id": "unique", "model": "gpt-5", "usage": ["input_tokens": 99]]
        try writeLines([old, codexRecord("first"), codexRecord("second"), unique],
                       to: home.appendingPathComponent(".codex/sessions/long.jsonl"))
        _ = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
        try await ledger.rollupAndPrune(now: now, retentionDays: 0)
        try sql("""
            UPDATE usage_events SET native_identity = NULL, usage_parser_version = 1;
            UPDATE ingested_files SET usage_parser_version = 1;
            """, at: ledgerURL)
        let query = "SELECT dedupe_key FROM usage_events ORDER BY id"
        let keys = try values(query, at: ledgerURL)

        // The retained scan drops an earlier element from the same file.
        // Two rows now have indistinguishable fields and overlapping old and
        // new positions; neither may receive the other's response ID.
        _ = await CostUsageScanner.scan(
            tool: .codex, homeDirectory: home.path, now: now, retentionDays: 30, eventSink: ledger
        )
        let recent = try await events(in: ledger)
        XCTAssertEqual(recent.count, 3)
        XCTAssertEqual(recent.compactMap { $0.nativeIdentity?.ids.first }, ["unique"])
        XCTAssertEqual(try values(query, at: ledgerURL), keys)
    }

    func testCodexAppendForkResumeAndCompressionKeepResponseIdentity() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = directory.appendingPathComponent("home")
        let ledger = try UsageEventLedger(url: directory.appendingPathComponent("ledger.sqlite"))
        let rollouts = home.appendingPathComponent(".codex/sessions")
        let parent = rollouts.appendingPathComponent("original.jsonl")
        let head: [String: Any] = ["type": "session_meta", "payload": ["id": session]]
        let original = codexRecord("original-response")
        try writeLines([head, original], to: parent)
        _ = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
        let beforeAppend = try await events(in: ledger)
        XCTAssertEqual(beforeAppend.map { $0.nativeIdentity?.ids }, [["original-response"]])

        let appended = codexRecord("appended-response", ordinal: 2)
        let handle = try FileHandle(forWritingTo: parent)
        try handle.seekToEnd()
        try handle.write(contentsOf: JSONSerialization.data(withJSONObject: appended, options: .sortedKeys))
        try handle.write(contentsOf: Data([10]))
        try handle.close()
        // A fork can copy the parent's events. Codex marks the inherited
        // prefix of this thread-spawned fork, which is excluded from usage.
        let forkHead: [String: Any] = ["type": "session_meta",
            "payload": ["id": "fork", "subagent_history_start_ordinal": 3]]
        try writeLines([forkHead, original, appended, codexRecord("fork-response", ordinal: 3)],
                       to: rollouts.appendingPathComponent("fork.jsonl"))

        // If a different kind of fork keeps history without an inheritance
        // marker, the existing local ledger still counts those rows. Sync
        // sees the same response identity, even under a different thread ID.
        try writeLines([["type": "session_meta", "payload": ["id": "copied-fork"]], original],
                       to: rollouts.appendingPathComponent("copied-fork.jsonl"))

        // Resume with the same session ID and a carried-in counter. The
        // following own response deliberately has the same counts.
        let usage = ["input_tokens": 50, "cached_input_tokens": 10, "output_tokens": 20]
        let snapshot: [String: Any] = ["type": "event_msg", "timestamp": iso,
            "payload": ["type": "token_count", "info": ["last_token_usage": usage]]]
        let turn: [String: Any] = ["type": "event_msg", "timestamp": iso, "payload": ["type": "task_started"]]
        try writeLines([head, snapshot, turn, codexRecord("resume-response")],
                       to: rollouts.appendingPathComponent("resume.jsonl"))
        // A legacy rollout can have the same session and file-local ordinal.
        try writeLines([head, turn, snapshot], to: rollouts.appendingPathComponent("legacy.jsonl"))
        _ = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
        let plain = try await events(in: ledger)
        XCTAssertEqual(plain.count, 6)
        let originalCopies = plain.filter { $0.nativeIdentity?.ids == ["original-response"] }
        XCTAssertEqual(Set(originalCopies.compactMap(\.sessionId)), [session, "copied-fork"])
        XCTAssertEqual(Set(plain.compactMap { $0.nativeIdentity?.ids.first }),
                       ["original-response", "appended-response", "fork-response", "resume-response"])
        XCTAssertEqual(plain.filter { $0.nativeIdentity == nil }.map(\.sessionId), [session])

        _ = try ZstdRawFrame.compressInPlace(parent)
        // A second empty home forces a full parse of the compressed copy.
        let copiedHome = directory.appendingPathComponent("compressed-copy")
        try FileManager.default.copyItem(at: home, to: copiedHome)
        try FileManager.default.removeItem(at: CostUsageScanCache.fileURL(homeDirectory: copiedHome.path, tool: .codex))
        let compressed = try UsageEventLedger(url: directory.appendingPathComponent("compressed.sqlite"))
        _ = await CostUsageScanner.scan(tool: .codex, homeDirectory: copiedHome.path, now: now, eventSink: compressed)
        let compressedEvents = try await events(in: compressed)
        XCTAssertEqual(compressedEvents.count, plain.count)
        XCTAssertEqual(Set(compressedEvents.compactMap { $0.nativeIdentity?.ids.first }),
                       Set(plain.compactMap { $0.nativeIdentity?.ids.first }))
        _ = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
        let rescanned = try await events(in: ledger)
        XCTAssertEqual(rescanned, plain)
    }

    func testSyncReadIsHalfOpenPaginatedAndCancellable() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = try UsageEventLedger(url: directory.appendingPathComponent("ledger.sqlite"))
        let start = Date(timeIntervalSince1970: TimeInterval(seconds))
        let end = start.addingTimeInterval(2)
        let sample = [-1, 0, 0, 1, 2].enumerated().map { index, offset in
            PricedUsageEvent(event: .init(
                date: start.addingTimeInterval(TimeInterval(offset)), model: "gpt-5",
                input: index, output: 1, cache: 0
            ), costMicros: 5)
        }
        try await ledger.ingest(.init(tool: .codex, filePath: directory.appendingPathComponent("sample").path,
                                      mtime: start, size: 5, events: sample))
        let page = try await ledger.usageSyncPage(from: start, to: end, pageSize: 2)
        XCTAssertEqual(page.events.map(\.freshInput), [3, 2])
        XCTAssertTrue(page.events.allSatisfy { $0.reportedCostMicros == nil })
        let more = try await ledger.usageSyncPage(from: start, to: end, after: page.nextCursor, pageSize: 2)
        XCTAssertEqual(more.events.map(\.freshInput), [1])
        XCTAssertNil(more.nextCursor)
        let fraction = try await ledger.usageSyncPage(
            from: start.addingTimeInterval(0.5), to: start.addingTimeInterval(1.5), pageSize: 2
        )
        XCTAssertEqual(fraction.events.map(\.freshInput), [3])

        try await ledger.ingest(.init(tool: .cursor, filePath: directory.appendingPathComponent("account").path,
                                      mtime: start, size: 5, events: sample))
        let perDevice = try await ledger.usageSyncPage(from: start, to: end, pageSize: 20)
        XCTAssertEqual(perDevice.events.map(\.freshInput), [3, 2, 1])
        let accountPage = try await ledger.usageSyncPage(from: start, to: end, pageSize: 1)
        XCTAssertTrue(accountPage.events.isEmpty)
        XCTAssertNotNil(accountPage.nextCursor)

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ledger.usageSyncPage(from: start, to: end, pageSize: 2)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    private func events(in ledger: UsageEventLedger) async throws -> [UsageSyncEvent] {
        try await ledger.usageSyncPage(from: now.addingTimeInterval(-86_400), to: now, pageSize: 100).events
    }

    private func values(_ query: String, at url: URL) throws -> [[String]] {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, query, -1, &statement, nil), SQLITE_OK)
        let prepared = try XCTUnwrap(statement)
        defer { sqlite3_finalize(prepared) }
        var rows: [[String]] = []
        var status = sqlite3_step(prepared)
        while status == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(prepared)).map { index in
                sqlite3_column_text(prepared, index).map { String(cString: $0) } ?? "NULL"
            })
            status = sqlite3_step(prepared)
        }
        XCTAssertEqual(status, SQLITE_DONE)
        return rows
    }

    private func scan(_ home: URL, into ledger: UsageEventLedger) async {
        for tool: ToolType in [.codex, .claude, .grok, .muse, .devin, .noQuotaHarness] {
            _ = await CostUsageScanner.scan(tool: tool, homeDirectory: home.path, now: now, eventSink: ledger)
        }
    }

    private func makeFixtures(_ home: URL) throws {
        for (filename, originator) in [("codex", "codex_cli_rs"), ("work", "codex_work_desktop")] {
            try writeLines([
                ["type": "session_meta", "payload": ["id": "session-\(filename)", "originator": originator, "cwd": project]],
                codexRecord("response-\(filename)")
            ], to: home.appendingPathComponent(".codex/sessions/\(filename).jsonl"))
        }

        let code = home.appendingPathComponent(".claude/projects/project/code.jsonl")
        let cowork = CostUsageScanner.claudeCoworkRoot(homeDirectory: home.path)
            .appendingPathComponent("space/0/local_\(session)/.claude/projects/project/cowork.jsonl")
        for (path, id) in [(code, "code"), (cowork, "cowork")] {
            let usage = [
                "input_tokens": 20, "output_tokens": 30, "cache_read_input_tokens": 10,
                "cache_creation_input_tokens": 8, "cache_creation": ["ephemeral_1h_input_tokens": 5],
                "speed": "fast"
            ] as [String: Any]
            try writeLines([[
                "type": "assistant", "timestamp": iso, "cwd": project,
                "sessionId": "session-\(id)", "requestId": "request-\(id)",
                "message": ["id": "message-\(id)", "model": "claude-opus-4-5", "usage": usage]
            ]], to: path)
        }

        let meta = ["eventId": "grok-event", "agentTimestampMs": seconds * 1_000] as [String: Any]
        let turn = ["inputTokens": 24, "cachedReadTokens": 4, "cacheCreationTokens": 3,
                    "outputTokens": 6, "costUsdTicks": 2_500_000]
        try writeLines([
            ["params": ["sessionId": session, "_meta": meta, "update": [
                "sessionUpdate": "turn_completed", "usage": ["modelUsage": ["grok-test": turn]]
            ]]],
            ["params": ["sessionId": session, "_meta": ["eventId": "grok-fallback", "agentTimestampMs": seconds * 1_000],
                        "update": ["sessionUpdate": "turn_completed", "usage": turn]]],
            ["params": ["sessionId": session, "_meta": ["eventId": "grok-failed", "agentTimestampMs": seconds * 1_000],
                        "update": ["sessionUpdate": "turn_completed", "stop_reason": "error"]]]
        ], to: home.appendingPathComponent(".grok/sessions/project/\(session)/updates.jsonl"))

        try writeLines([[
            "id": "muse-record", "recorded_at": seconds * 1_000_000, "stream": ["kind": "session", "id": session],
            "payload_type": "runtime.session",
            "payload": ["kind": "run", "event": ["kind": "model_completed", "model": "muse-spark-1.3",
                        "usage": ["input_tokens": 40, "cached_tokens": 5, "output_tokens": 12]]]
        ]], to: home.appendingPathComponent(".local/share/muse/sessions/2026/05/28/\(session)/session.jsonl"))

        let devin = CostUsageScanner.devinDatabaseURL(homeDirectory: home.path)
        try sql("""
            CREATE TABLE sessions(id TEXT PRIMARY KEY, working_directory TEXT);
            CREATE TABLE message_nodes(row_id INTEGER PRIMARY KEY, session_id TEXT, node_id INTEGER,
                                       chat_message TEXT, created_at INTEGER);
            INSERT INTO sessions VALUES('devin-session', '\(project)');
            INSERT INTO message_nodes VALUES(1, 'devin-session', 1,
                '{"role":"assistant","metadata":{"request_id":"devin-request","generation_model":"swe-1.7-high",
                "metrics":{"input_tokens":24,"output_tokens":6,"cache_read_tokens":4}}}', \(seconds));
            """, at: devin)

        try writeLines([
            ["type": "session", "id": session, "cwd": project, "version": 4, "createdAt": seconds * 1_000],
            ["type": "assistant/message", "seq": 1, "time": seconds * 1_000, "data": [
                "message": ["id": "deepseek-message", "source": ["model": "deepseek-v4",
                   "replayState": ["response": ["responseId": "deepseek-response"]]]],
                "usage": ["inputTokens": 11, "outputTokens": 7, "cacheReadTokens": 3]
            ]]
        ], to: home.appendingPathComponent(".dsh/sessions/project/\(session)/session.v4.jsonl"))

        try sql("""
            CREATE TABLE session (id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, slug TEXT,
                directory TEXT, title TEXT, version TEXT, time_created INTEGER, time_updated INTEGER,
                time_archived INTEGER, model TEXT);
            CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER,
                time_updated INTEGER, data TEXT);
            INSERT INTO session VALUES('ses_test', 'project', NULL, 'slug', '\(project)', 'Test',
                '1.14.28', \(seconds * 1_000), \(seconds * 1_000), NULL, NULL);
            INSERT INTO message VALUES('msg_test', 'ses_test', \(seconds * 1_000), \(seconds * 1_000),
                '{"role":"assistant","modelID":"unlisted","tokens":{"input":7,"output":11,"reasoning":2,
                "cache":{"read":3,"write":2}}}');
            """, at: OpenCodeSessionAdapter.databaseURL(homeDirectory: home.path))

        for harness in ["workbuddy", "codebuddy"] {
            try writeLines([[
                "type": "message", "role": "assistant", "sessionId": session, "cwd": project, "timestamp": seconds * 1_000,
                "providerData": ["messageId": "\(harness)-reply", "model": "unlisted",
                                 "usage": ["inputTokens": 13, "outputTokens": 17]]
            ]], to: home.appendingPathComponent(".\(harness)/projects/project/\(session).jsonl"))
        }
    }

    private func codexRecord(_ id: String, ordinal: Int = 1) -> [String: Any] {
        [
            "type": "token_usage_record", "timestamp": iso, "ordinal": ordinal,
            "payload": ["response_id": id, "model": "gpt-5",
                        "usage": ["input_tokens": 50, "cached_input_tokens": 10, "output_tokens": 20]]
        ]
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func writeLines(_ lines: [[String: Any]], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var contents = Data()
        for line in lines {
            contents.append(try JSONSerialization.data(withJSONObject: line, options: .sortedKeys))
            contents.append(10)
        }
        try contents.write(to: url)
    }

    private func sql(_ sql: String, at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        let code = sqlite3_open(url.path, &db)
        defer { sqlite3_close(db) }
        XCTAssertEqual(code, SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }
}
