import XCTest
import SQLite3
@testable import VibeBarCore

/// The second batch of usage-accounting corrections: Codex usage records and
/// thread tiers, Claude one-hour cache writes and cross-session copies,
/// whole-request long-context pricing, Gemini's two sources, and request
/// status.
final class UsageAccountingCorrectionsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_784_000)
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarAccounting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        PricingResolver.testOverride = PricingHardcoded.fallback
    }

    override func tearDownWithError() throws {
        PricingResolver.testOverride = nil
        try? FileManager.default.removeItem(at: home)
    }

    private var stamp: String { ISO8601DateFormatter().string(from: now.addingTimeInterval(-600)) }

    private func write(_ lines: [String], to relative: String) throws -> URL {
        let url = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func scan(_ tool: ToolType, sink: (any CostUsageEventSink)? = nil) async throws -> CostSnapshot {
        let scanned = await CostUsageScanner.scan(tool: tool, homeDirectory: home.path, now: now, eventSink: sink)
        return try XCTUnwrap(scanned)
    }

    // MARK: - Codex usage records (7)

    /// A rollout with `token_usage_record`s is counted from them, one per
    /// response: a response whose record has no `token_count` after it (the
    /// turn ended, a compaction) still counts, and a repeated `response_id`
    /// counts once.
    func testCodexCountsEveryUsageRecordOnce() async throws {
        func record(_ id: String, input: Int, cached: Int, output: Int) -> String {
            #"{"timestamp":"\#(stamp)","type":"token_usage_record","payload":{"thread_id":"t","turn_id":"u","response_id":"\#(id)","usage":{"input_tokens":\#(input),"cached_input_tokens":\#(cached),"cache_write_input_tokens":0,"output_tokens":\#(output),"reasoning_output_tokens":0,"total_tokens":\#(input + output)}}}"#
        }
        func tokenCount(total: Int, last: Int) -> String {
            #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(total),"cached_input_tokens":0,"output_tokens":0},"last_token_usage":{"input_tokens":\#(last),"cached_input_tokens":0,"output_tokens":0}}}}"#
        }
        _ = try write([
            #"{"timestamp":"\#(stamp)","type":"turn_context","payload":{"model":"gpt-5"}}"#,
            record("resp-1", input: 1_000, cached: 400, output: 10),
            tokenCount(total: 1_000, last: 1_000),
            record("resp-2", input: 2_000, cached: 0, output: 20),
            record("resp-2", input: 2_000, cached: 0, output: 20)
        ], to: ".codex/sessions/2026/09/30/rollout-2026-09-30T10-00-00-a.jsonl")
        let sink = CollectingSink()
        let snapshot = try await scan(.codex, sink: sink)
        XCTAssertEqual(snapshot.allTimeTokens, 1_010 + 2_020)
        let events = await sink.events.map(\.event)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.first?.input, 600)
        XCTAssertEqual(events.first?.cache, 400)
    }

    /// Without any tier in the rollout a request is undetermined: stored
    /// with no tier and priced at the standard rate, whatever today's
    /// config says.
    func testCodexRequestWithoutATierIsUndeterminedAndStandardPriced() async throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try #"service_tier = "ultrafast""#.write(
            to: home.appendingPathComponent(".codex/config.toml"), atomically: true, encoding: .utf8
        )
        _ = try write([
            #"{"timestamp":"\#(stamp)","type":"turn_context","payload":{"model":"gpt-5"}}"#,
            #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000000,"cached_input_tokens":0,"output_tokens":0}}}}"#
        ], to: ".codex/sessions/2026/09/30/rollout-2026-09-30T10-00-00-b.jsonl")
        let sink = CollectingSink()
        let snapshot = try await scan(.codex, sink: sink)
        let standard = try XCTUnwrap(CostUsagePricing.codexCostUSD(
            model: "gpt-5", inputTokens: 1_000_000, cachedInputTokens: 0, outputTokens: 0, serviceTier: "default"
        ))
        XCTAssertEqual(snapshot.allTimeCostUSD, standard, accuracy: 1e-9)
        let events = await sink.events
        XCTAssertEqual(events.map(\.event.serviceTier), [nil])
    }

    /// A usage record knows only the thread's current tier; when the
    /// `token_count` it pairs with names the response's own tier, the record
    /// takes it. One that names none leaves the record's tier alone.
    func testCodexRecordTakesTheTierItsTokenCountNamed() async throws {
        func record(_ id: String, input: Int) -> String {
            #"{"timestamp":"\#(stamp)","type":"token_usage_record","payload":{"thread_id":"t","turn_id":"u","response_id":"\#(id)","usage":{"input_tokens":\#(input),"cached_input_tokens":0,"cache_write_input_tokens":0,"output_tokens":0,"reasoning_output_tokens":0,"total_tokens":\#(input)}}}"#
        }
        _ = try write([
            #"{"timestamp":"\#(stamp)","type":"turn_context","payload":{"model":"gpt-5"}}"#,
            #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"task_started","turn_id":"u"}}"#,
            record("resp-1", input: 1_000),
            #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"token_count","info":{"service_tier":"priority","total_token_usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":0},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":0}}}}"#,
            record("resp-2", input: 2_000),
            #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":3000,"cached_input_tokens":0,"output_tokens":0},"last_token_usage":{"input_tokens":2000,"cached_input_tokens":0,"output_tokens":0}}}}"#
        ], to: ".codex/sessions/2026/09/30/rollout-2026-09-30T10-00-00-c.jsonl")
        let sink = CollectingSink()
        _ = try await scan(.codex, sink: sink)
        let events = await sink.events.map(\.event)
        XCTAssertEqual(events.map(\.input), [1_000, 2_000])
        XCTAssertEqual(events.map(\.serviceTier), ["priority", nil])
        XCTAssertGreaterThanOrEqual(CostUsageScanner.codexParserVersion, 4)
    }

    // MARK: - Claude one-hour cache writes (5)

    func testClaudeOneHourCacheWritesCostTwiceTheInputRate() throws {
        let entry = try XCTUnwrap(PricingHardcoded.fallback.providers.claude.models["claude-sonnet-4-5"])
        let fiveMinute = CostUsagePricing.claudeCostUSD(
            pricing: entry, inputTokens: 0, cacheReadInputTokens: 0,
            cacheCreationInputTokens: 100_000, outputTokens: 0, isFast: false
        )
        let split = CostUsagePricing.claudeCostUSD(
            pricing: entry, inputTokens: 0, cacheReadInputTokens: 0,
            cacheCreationInputTokens: 100_000, outputTokens: 0, isFast: false,
            cacheCreation1hInputTokens: 60_000
        )
        XCTAssertEqual(fiveMinute, entry.cacheCreation * 100_000, accuracy: 1e-9)
        XCTAssertEqual(split, entry.cacheCreation * 40_000 + entry.input * 2 * 60_000, accuracy: 1e-9)
    }

    /// A day folded into rollups while its model had no price keeps the
    /// one-hour part of its cache writes, so the revision that prices the
    /// model bills those writes at the one-hour rate, not the 5-minute one.
    func testRepricedRollupKeepsTheOneHourWriteSplit() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("RollupOneHour")
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = PricingHardcoded.fallback
        PricingResolver.testOverride = base
        _ = try await ledger.prepareForPricingRevision("before")
        let old = now.addingTimeInterval(-60 * 86_400)
        let event = CostUsageScanCache.ParsedEvent(
            date: old, model: "claude-later-9", input: 0, output: 0, cache: 100_000, cacheCreation: 100_000,
            sessionId: "s", messageId: "msg", requestId: "req", harness: .claudeCode, cacheCreation1h: 60_000
        )
        try await ledger.ingest(UsageEventFileBatch(
            tool: .claude, filePath: "/Users/example/.claude/projects/p/s.jsonl", mtime: old, size: 1,
            events: [UsageLedgerFixtures.priced(event, costUSD: nil)]
        ))
        try await ledger.rollupAndPrune(now: now, detailDays: 30, retentionDays: 365)
        let folded = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(folded.unpricedRequests, 1)

        var claude = base.providers.claude.models
        let entry = PricingDataSet.ClaudeEntry(input: 3e-6, output: 15e-6, cacheCreation: 3.75e-6, cacheRead: 0.3e-6)
        claude["claude-later-9"] = entry
        PricingResolver.testOverride = PricingDataSet(
            schemaVersion: base.schemaVersion, updatedAt: "after", calculationVersion: base.calculationVersion,
            providers: .init(
                codex: base.providers.codex, claude: .init(displayName: "Anthropic", models: claude),
                gemini: base.providers.gemini, grok: base.providers.grok, antigravity: base.providers.antigravity,
                muse: base.providers.muse, mistral: base.providers.mistral, cognition: base.providers.cognition
            )
        )
        _ = try await ledger.prepareForPricingRevision("after")
        let repriced = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(repriced.unpricedRequests, 0)
        let expected = 40_000 * entry.cacheCreation + 60_000 * entry.input * CostUsagePricing.claudeOneHourCacheWriteMultiplier
        XCTAssertEqual(repriced.costMicros, PricedUsageEvent.micros(fromUSD: expected))
    }

    func testClaudeScanReadsTheOneHourWriteSplit() async throws {
        let usage = #""usage":{"input_tokens":10,"cache_read_input_tokens":0,"cache_creation_input_tokens":1000,"output_tokens":5,"cache_creation":{"ephemeral_5m_input_tokens":400,"ephemeral_1h_input_tokens":600}}"#
        _ = try write([
            #"{"type":"assistant","timestamp":"\#(stamp)","sessionId":"s","requestId":"req_1","message":{"id":"msg_1","model":"claude-sonnet-4-5",\#(usage)}}"#
        ], to: ".claude/projects/p/s.jsonl")
        let sink = CollectingSink()
        _ = try await scan(.claude, sink: sink)
        let collected = await sink.events
        let event = try XCTUnwrap(collected.first)
        XCTAssertEqual(event.event.cacheCreation1h, 600)
        let entry = try XCTUnwrap(PricingHardcoded.fallback.providers.claude.models["claude-sonnet-4-5"])
        let expected = 10 * entry.input + 400 * entry.cacheCreation + 600 * entry.input * 2 + 5 * entry.output
        XCTAssertEqual(Double(event.costMicros ?? 0) / 1_000_000, expected, accuracy: 1e-6)
    }

    // MARK: - Claude copies across sessions (6)

    /// A resumed session repeats the response it carried over: the cost
    /// snapshot counts the response once.
    func testClaudeResponseCopiedIntoAnotherSessionCountsOnce() async throws {
        func line(_ session: String) -> String {
            #"{"type":"assistant","timestamp":"\#(stamp)","sessionId":"\#(session)","requestId":"req_1","message":{"id":"msg_1","model":"claude-sonnet-4-5","usage":{"input_tokens":100,"output_tokens":10}}}"#
        }
        _ = try write([line("first")], to: ".claude/projects/p/first.jsonl")
        _ = try write([line("resumed")], to: ".claude/projects/p/resumed.jsonl")
        let snapshot = try await scan(.claude)
        XCTAssertEqual(snapshot.allTimeTokens, 110)
    }

    /// Ledgers that stored each copy under its own session key are re-keyed
    /// in place, once: the copies collapse to one row, no row is re-derived.
    func testClaudeRowsAreRekeyedByMessageOnce() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("ClaudeRekey")
        defer { try? FileManager.default.removeItem(at: directory) }
        for session in ["a", "b"] {
            try await ledger.ingest(UsageLedgerFixtures.batch(
                tool: .claude, path: "/Users/example/.claude/projects/p/\(session).jsonl", size: 1,
                events: [UsageLedgerFixtures.priced(UsageLedgerFixtures.event(
                    date: now, model: "claude-sonnet-4-5", input: 100, output: 0,
                    sessionId: session, messageId: "msg_1", requestId: "req_1",
                    isSidechain: false, pathRole: .parent, sourceKey: "src-\(session)"
                ))]
            ))
        }
        // Join startup maintenance before editing the fixture through another connection.
        await ledger.optimizeStorage()
        // Rewind to the old shape: one row per session, keys that differ.
        try execute(directory, """
            UPDATE usage_events SET dedupe_key = 'old-' || session_id;
            INSERT INTO usage_events(tool, ts, day, model, fresh_input, session_id, message_id, request_id,
                                     source_key, dedupe_key, is_sidechain, path_role)
                SELECT tool, ts, day, model, fresh_input, 'b', message_id, request_id, 'src-b', 'old-b2', 0, 'parent'
                  FROM usage_events LIMIT 1;
            DELETE FROM ledger_meta WHERE key = '\(UsageEventLedger.claudeMessageKeyMigrationKey)';
            """)
        XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM usage_events"), [["2"]])
        let url = directory.appendingPathComponent("usage_events.sqlite3")
        let upgraded = try UsageEventLedger(url: url)
        try await upgraded.runReingestMigrationsIfNeeded()
        XCTAssertEqual(try ledgerRows(directory, "SELECT session_id FROM usage_events"), [["a"]])
        XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM ingested_files WHERE tool = 'claude'"), [["0"]])
        // Once. The newly opened ledger also schedules startup maintenance.
        await upgraded.optimizeStorage()
        try execute(directory, "UPDATE usage_events SET dedupe_key = 'old-again'")
        let third = try UsageEventLedger(url: url)
        try await third.runReingestMigrationsIfNeeded()
        XCTAssertEqual(try ledgerRows(directory, "SELECT dedupe_key FROM usage_events"), [["old-again"]])
    }

    // MARK: - Gemini's two sources (10)

    /// A request in both a chat file and the telemetry log counts once,
    /// from the chat file; telemetry for a session no chat file holds still
    /// counts.
    func testGeminiTelemetryDuplicateOfAChatRequestIsDropped() async throws {
        _ = try write([
            #"{"sessionId":"shared-session","projectHash":"h"}"#,
            #"{"id":"m1","type":"gemini","timestamp":"\#(stamp)","model":"gemini-2.5-flash","tokens":{"input":1000,"output":100,"cached":0,"thoughts":0,"tool":0,"total":1100}}"#
        ], to: ".gemini/tmp/h/chats/session-1.jsonl")
        func telemetry(_ session: String, input: Int) -> String {
            #"{"timestamp":"\#(stamp)","body":"gemini_cli.api_response","attributes":{"event.name":"gemini_cli.api_response","session.id":"\#(session)","model":"gemini-2.5-flash","input_token_count":\#(input),"output_token_count":100,"cached_content_token_count":0,"prompt_id":"p"}}"#
        }
        _ = try write([telemetry("shared-session", input: 1_000), telemetry("telemetry-only", input: 500)],
                      to: ".gemini/telemetry.log")
        let snapshot = try await scan(.gemini)
        XCTAssertEqual(snapshot.allTimeTokens, 1_100 + 600)
    }

    // MARK: - Request status (C)

    /// A Grok turn that ended in an error is a failed request: no tokens, no
    /// cost, out of every total, counted on its own and listed under a
    /// failed-only filter.
    func testGrokErroredTurnIsAFailedRequest() async throws {
        let ms = Int64(now.addingTimeInterval(-600).timeIntervalSince1970 * 1000)
        _ = try write([
            #"{"method":"session/update","params":{"_meta":{"agentTimestampMs":\#(ms),"eventId":"ok"},"sessionId":"s","update":{"sessionUpdate":"turn_completed","stop_reason":"end_turn","usage":{"inputTokens":1000,"cachedReadTokens":0,"cacheCreationTokens":0,"outputTokens":10,"modelUsage":{"grok-build":{"inputTokens":1000,"cachedReadTokens":0,"cacheCreationTokens":0,"outputTokens":10}}}}}}"#,
            #"{"method":"session/update","params":{"_meta":{"agentTimestampMs":\#(ms + 1000),"eventId":"bad"},"sessionId":"s","update":{"sessionUpdate":"turn_completed","stop_reason":"error","agent_result":"x"}}}"#
        ], to: ".grok/sessions/c/s/updates.jsonl")
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("GrokFailed")
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = try await scan(.grok, sink: ledger)
        XCTAssertEqual(snapshot.allTimeTokens, 1_010)

        let filter = UsageLedgerFixtures.wideFilter(around: now)
        let summary = try await ledger.summary(filter)
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.failedRequests, 1)
        XCTAssertEqual(summary.realTotalTokens, 1_010)
        XCTAssertEqual(summary.unpricedRequests, 0)

        var failedOnly = filter
        failedOnly.statuses = [.failed]
        let page = try await ledger.requestPage(failedOnly, pageSize: 10)
        XCTAssertEqual(page.rows.map(\.status), [.failed])
        XCTAssertEqual(page.rows.first?.totalTokens, 0)
        let models = try await ledger.modelStats(filter)
        XCTAssertEqual(models.map(\.requests), [1])
    }

    /// A status filter narrows the listed rows and the failed count only:
    /// asking for failed requests, alone or beside other statuses, never
    /// turns them into requests, tokens or cost.
    func testStatusFilterNeverPutsFailedRequestsInTotals() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("StatusTotals")
        defer { try? FileManager.default.removeItem(at: directory) }
        let at = now.addingTimeInterval(-600)
        let ok = UsageLedgerFixtures.event(date: at, model: "m", input: 100, output: 10, messageId: "ok")
        let bad = CostUsageScanCache.ParsedEvent(
            date: at.addingTimeInterval(1), model: "m", input: 0, output: 0, cache: 0,
            messageId: "bad", harness: .grokBuild, requestStatus: .failed
        )
        try await ledger.ingest(UsageEventFileBatch(
            tool: .grok, filePath: "/Users/example/.grok/sessions/c/s/updates.jsonl",
            mtime: at, size: 1,
            events: [UsageLedgerFixtures.priced(ok, costUSD: 0.01), UsageLedgerFixtures.priced(bad, costUSD: 0)],
            sourceKey: "grok-s"
        ))
        let plain = UsageLedgerFixtures.wideFilter(around: now)
        for statuses in [[UsageRequestStatusFilter.failed], [.failed, .succeeded, .unknown], [.succeeded, .unknown]] {
            var filter = plain
            filter.statuses = statuses
            let summary = try await ledger.summary(filter)
            XCTAssertEqual(summary.requests, 1, "\(statuses)")
            XCTAssertEqual(summary.realTotalTokens, 110, "\(statuses)")
            XCTAssertEqual(summary.costMicros, 10_000, "\(statuses)")
            XCTAssertEqual(summary.failedRequests, statuses.contains(.failed) ? 1 : 0, "\(statuses)")
            let models = try await ledger.modelStats(filter)
            XCTAssertEqual(models.map(\.requests), [1], "\(statuses)")
            let harnesses = try await ledger.harnessStats(filter)
            XCTAssertEqual(harnesses.map(\.requests), [1], "\(statuses)")
        }
        var failedOnly = plain
        failedOnly.statuses = [.failed]
        let page = try await ledger.requestPage(failedOnly, pageSize: 10)
        XCTAssertEqual(page.rows.map(\.status), [.failed])
        XCTAssertEqual(page.totalCount, 1)
        let summary = try await ledger.summary(plain)
        XCTAssertEqual(summary.failedRequests, 1)
        let facts = try await ledger.dashboardFacts(plain)
        XCTAssertEqual(facts.failed, [.init(harness: .grokBuild, listed: 1, folded: 0)])
        XCTAssertEqual(facts.days.reduce(0) { $0 + $1.requests }, 1)
    }

    /// Claude Code's refused-request message is a failed request.
    func testClaudeApiErrorMessageIsAFailedRequest() async throws {
        _ = try write([
            #"{"type":"assistant","timestamp":"\#(stamp)","sessionId":"s","isApiErrorMessage":true,"message":{"id":"msg_err","model":"<synthetic>","usage":{"input_tokens":0,"output_tokens":0}}}"#
        ], to: ".claude/projects/p/s.jsonl")
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("ClaudeFailed")
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = try await scan(.claude, sink: ledger)
        XCTAssertEqual(snapshot.allTimeTokens, 0)
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(summary.requests, 0)
        XCTAssertEqual(summary.failedRequests, 1)
        XCTAssertEqual(summary.unpricedRequests, 0)
    }

    // MARK: - History correction v5

    func testHistoryCorrectionsFiveThroughEightQueueAllAffectedScanners() async throws {
        let url = home.appendingPathComponent("cost_history.json")
        try #"{"schemaVersion":2,"calculationVersion":\#(CostUsagePricing.calculationVersion),"historyCorrectionVersion":4,"entries":[]}"#
            .write(to: url, atomically: true, encoding: .utf8)
        let store = CostHistoryStore(fileURL: url)
        _ = await store.history(for: .codex)
        await store.flushPendingWrites()
        let raw = try String(contentsOf: url, encoding: .utf8)
        for tool in ["codex", "claude", "antigravity", "gemini", "grok"] {
            XCTAssertTrue(raw.contains(#""\#(tool)""#), "\(tool) pending: \(raw)")
        }
        XCTAssertTrue(raw.contains(#""historyCorrectionVersion":8"#), raw)
    }

    // MARK: - Review round (#484)

    /// A rollout that records usage for some responses and not others: the
    /// recorded ones count from their records, the rest from their
    /// `token_count`, nothing twice — and a snapshot written before any turn
    /// of the file (the state a resumed thread carried in) not at all.
    func testCodexMixedRolloutCountsUnrecordedResponsesOnce() async throws {
        func tokenCount(total: (Int, Int, Int), last: (Int, Int, Int)) -> String {
            #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(total.0),"cached_input_tokens":\#(total.1),"output_tokens":\#(total.2)},"last_token_usage":{"input_tokens":\#(last.0),"cached_input_tokens":\#(last.1),"output_tokens":\#(last.2)}}}}"#
        }
        let record = #"{"timestamp":"\#(stamp)","type":"token_usage_record","payload":{"thread_id":"t","turn_id":"a","response_id":"resp-a","usage":{"input_tokens":1000,"cached_input_tokens":200,"cache_write_input_tokens":0,"output_tokens":100,"reasoning_output_tokens":0,"total_tokens":1100}}}"#
        _ = try write([
            #"{"timestamp":"\#(stamp)","type":"turn_context","payload":{"model":"gpt-5"}}"#,
            // Carried in from the thread this rollout resumes.
            tokenCount(total: (90_000, 0, 900), last: (9_000, 0, 90)),
            #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"task_started","turn_id":"a"}}"#,
            tokenCount(total: (91_000, 200, 1_000), last: (1_000, 200, 100)),
            record,
            tokenCount(total: (93_000, 1_700, 1_300), last: (2_000, 1_500, 300))
        ], to: ".codex/sessions/2026/09/30/rollout-2026-09-30T10-00-00-mixed.jsonl")
        let snapshot = try await scan(.codex)
        XCTAssertEqual(snapshot.allTimeTokens, 1_100 + 2_300)
    }

    /// A chat file that appears after its session's telemetry was ingested
    /// replaces the telemetry rows, though the log itself did not change.
    func testGeminiTelemetryRowsGiveWayWhenTheChatFileAppears() async throws {
        let telemetry = #"{"timestamp":"\#(stamp)","body":"gemini_cli.api_response","attributes":{"event.name":"gemini_cli.api_response","session.id":"later-chat","model":"gemini-2.5-flash","input_token_count":1000,"output_token_count":100,"cached_content_token_count":0,"prompt_id":"p"}}"#
        _ = try write([telemetry], to: ".gemini/telemetry.log")
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("GeminiLateChat")
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await scan(.gemini, sink: ledger)
        _ = try write([
            #"{"sessionId":"later-chat","projectHash":"h"}"#,
            #"{"id":"m1","type":"gemini","timestamp":"\#(stamp)","model":"gemini-2.5-flash","tokens":{"input":1000,"output":100,"cached":0,"thoughts":0,"tool":0,"total":1100}}"#
        ], to: ".gemini/tmp/h/chats/session-1.jsonl")
        let snapshot = try await scan(.gemini, sink: ledger)
        XCTAssertEqual(snapshot.scanCoverage?.isComplete, true)
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.realTotalTokens, 1_100)
    }

    /// A Mistral share folded unpriced and later priced moves its rollup
    /// once: when the session grows afterwards, the day's cost is the new
    /// share's, and the unpriced count never goes below zero.
    func testRepricingAFoldedShareKeepsTheRollupConsistent() async throws {
        PricingResolver.testOverride = nil
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("FoldedShareReprice")
        defer { try? FileManager.default.removeItem(at: directory) }
        let start = now.addingTimeInterval(-40 * 86_400)
        func session(_ input: Int, cost: Double?, size: Int64) -> UsageEventFileBatch {
            UsageEventFileBatch(
                tool: .mistralVibe, filePath: "/v/session_1/meta.json",
                mtime: Date(timeIntervalSince1970: 1_700_000_000), size: size,
                events: [UsageLedgerFixtures.priced(UsageLedgerFixtures.event(
                    date: start, model: "fixture-vibe", input: input, output: 0
                ), costUSD: cost)],
                sourceKey: "vibe-session-1"
            )
        }
        try await ledger.ingest(session(1_000_000, cost: nil, size: 1))
        try await ledger.rollupAndPrune(now: now, detailDays: 30, retentionDays: 365)

        let base = PricingHardcoded.fallback
        PricingResolver.testOverride = PricingDataSet(
            schemaVersion: base.schemaVersion, updatedAt: "fixture-priced",
            calculationVersion: base.calculationVersion,
            providers: .init(
                codex: base.providers.codex, claude: base.providers.claude, gemini: base.providers.gemini,
                grok: base.providers.grok, antigravity: base.providers.antigravity,
                muse: base.providers.muse,
                mistral: .init(displayName: "Mistral AI", models: ["fixture-vibe": .init(input: 1e-6, output: 1e-6, cacheRead: nil)]),
                cognition: base.providers.cognition
            )
        )
        _ = try await ledger.repriceForPricingRevision("fixture-priced-\(UUID().uuidString)")
        XCTAssertEqual(try ledgerRows(directory, "SELECT cost_micros, unpriced FROM usage_daily_rollups WHERE tool = 'mistralVibe'"),
                       [["1000000", "0"]])

        try await ledger.ingest(session(2_000_000, cost: 2.0, size: 2))
        XCTAssertEqual(try ledgerRows(directory, "SELECT cost_micros, unpriced FROM usage_daily_rollups WHERE tool = 'mistralVibe'"),
                       [["2000000", "0"]])
    }

    /// Failed requests outlive their detail rows as a per-day count, so the
    /// failed total does not shrink when a day is folded.
    func testFailedRequestsSurviveFolding() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("FailedFolded")
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = now.addingTimeInterval(-40 * 86_400)
        try await ledger.ingest(UsageLedgerFixtures.batch(
            tool: .grok, path: "/g/s/updates.jsonl", size: 1,
            events: [
                UsageLedgerFixtures.priced(CostUsageScanCache.ParsedEvent(
                    date: old, model: "grok-build", input: 0, output: 0, cache: 0,
                    messageId: "bad", requestStatus: .failed
                ), costUSD: 0),
                UsageLedgerFixtures.priced(CostUsageScanCache.ParsedEvent(
                    date: old, model: "grok-build", input: 100, output: 0, cache: 0,
                    messageId: "ok", requestStatus: .succeeded
                ), costUSD: 0.01)
            ]
        ))
        let filter = UsageLedgerFixtures.wideFilter(around: now)
        let before = try await ledger.summary(filter)
        XCTAssertEqual(before.failedRequests, 1)
        try await ledger.rollupAndPrune(now: now, detailDays: 30, retentionDays: 365)
        let after = try await ledger.summary(filter)
        XCTAssertEqual(after.failedRequests, 1)
        XCTAssertEqual(after.requests, 1)
        XCTAssertEqual(after.realTotalTokens, 100)
    }

    /// A carried-in snapshot equal to a later response must not take that
    /// response's record: the response is counted once.
    func testCarriedInSnapshotNeverTakesALaterResponsesRecord() async throws {
        let tokenCount = #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000,"cached_input_tokens":200,"output_tokens":100}}}}"#
        let record = #"{"timestamp":"\#(stamp)","type":"token_usage_record","payload":{"thread_id":"t","turn_id":"a","response_id":"resp-a","usage":{"input_tokens":1000,"cached_input_tokens":200,"cache_write_input_tokens":0,"output_tokens":100,"reasoning_output_tokens":0,"total_tokens":1100}}}"#
        _ = try write([
            #"{"timestamp":"\#(stamp)","type":"turn_context","payload":{"model":"gpt-5"}}"#,
            tokenCount,
            #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"task_started","turn_id":"a"}}"#,
            tokenCount,
            record
        ], to: ".codex/sessions/2026/09/30/rollout-2026-09-30T10-00-00-carried.jsonl")
        let snapshot = try await scan(.codex)
        XCTAssertEqual(snapshot.allTimeTokens, 1_100)
    }

    /// A session a chat file covered stays covered after the file is
    /// deleted: its chat rows stay in the ledger, and the telemetry log does
    /// not bring the same requests back.
    func testDeletedChatFileDoesNotBringTelemetryBack() async throws {
        let telemetry = #"{"timestamp":"\#(stamp)","body":"gemini_cli.api_response","attributes":{"event.name":"gemini_cli.api_response","session.id":"covered","model":"gemini-2.5-flash","input_token_count":1000,"output_token_count":100,"cached_content_token_count":0,"prompt_id":"p"}}"#
        _ = try write([telemetry], to: ".gemini/telemetry.log")
        let chat = try write([
            #"{"sessionId":"covered","projectHash":"h"}"#,
            #"{"id":"m1","type":"gemini","timestamp":"\#(stamp)","model":"gemini-2.5-flash","tokens":{"input":1000,"output":100,"cached":0,"thoughts":0,"tool":0,"total":1100}}"#
        ], to: ".gemini/tmp/h/chats/session-1.jsonl")
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("GeminiChatDeleted")
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await scan(.gemini, sink: ledger)
        try FileManager.default.removeItem(at: chat)
        let snapshot = try await scan(.gemini, sink: ledger)
        XCTAssertEqual(snapshot.allTimeTokens, 0, "the scan no longer sees the chat, and the telemetry stays dropped")
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.realTotalTokens, 1_100)
    }

    func testGeminiWithholdsTelemetryWhenLeftoverLegacyCoverageIsStale() async throws {
        let covered = #"{"timestamp":"\#(stamp)","body":"gemini_cli.api_response","attributes":{"event.name":"gemini_cli.api_response","session.id":"covered","model":"gemini-2.5-flash","input_token_count":2000,"output_token_count":100,"prompt_id":"p"}}"#
        let uncovered = #"{"timestamp":"\#(stamp)","body":"gemini_cli.api_response","attributes":{"event.name":"gemini_cli.api_response","session.id":"other","model":"gemini-2.5-flash","input_token_count":300,"output_token_count":100,"prompt_id":"q"}}"#
        let telemetry = try write([covered], to: ".gemini/telemetry.log")
        let chat = try write([
            #"{"sessionId":"covered","projectHash":"h"}"#,
            #"{"id":"m1","type":"gemini","timestamp":"\#(stamp)","model":"gemini-2.5-flash","tokens":{"input":1000,"output":100}}"#,
        ], to: ".gemini/tmp/h/chats/session-1.jsonl")
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("GeminiLegacyWitness")
        defer { try? FileManager.default.removeItem(at: directory) }
        var old = CostUsageScanCache()
        old.coveredSessions = ["older"]
        let legacyData = try JSONEncoder().encode(old)
        let legacy = CostUsageScanCache.legacyFileURL(homeDirectory: home.path, tool: .gemini)
        let sqlite = CostUsageScanCache.fileURL(homeDirectory: home.path, tool: .gemini)
        let witness = sqlite.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scan-cache-gemini.seen")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try legacyData.write(to: legacy)
        let initial = try await scan(.gemini, sink: ledger)
        XCTAssertEqual(initial.allTimeTokens, 1_100)
        XCTAssertTrue(FileManager.default.fileExists(atPath: witness.path))
        XCTAssertEqual(Set(CostUsageScanCache.load(homeDirectory: home.path, tool: .gemini).coveredSessions ?? []),
                       ["older", "covered"])
        // Model an old JSON copy that survived the migration's best-effort cleanup.
        try legacyData.write(to: legacy)
        try FileManager.default.removeItem(at: sqlite)
        try FileManager.default.removeItem(at: chat)
        try Data([covered, uncovered].joined(separator: "\n").utf8).write(to: telemetry)

        for _ in 0..<2 {
            let snapshot = await CostUsageScanner.scan(tool: .gemini, homeDirectory: home.path, now: now, eventSink: ledger)
            XCTAssertNil(snapshot, "legacy coverage omits the chat already counted in the ledger")
            let complete = await ledger.quotaCapacityScanIsComplete(for: .gemini)
            XCTAssertFalse(complete)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertEqual(CostUsageScanCache.recoveryWarnings(homeDirectory: home.path),
                       [.geminiCoverageLost, .historyEvidenceLost])
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.realTotalTokens, 1_100)
    }

    func testGeminiDeferredMigrationDoesNotRecountDeletedChat() async throws {
        try await assertGeminiKeepsDeletedChatAccounting(deferMigration: true)
    }

    func testGeminiUnreadableHeaderDoesNotRecountDeletedChat() async throws {
        try await assertGeminiKeepsDeletedChatAccounting(deferMigration: false)
    }

    func testGeminiHeaderRepairRecoversCoverageFromCheckpoint() async throws {
        try await assertGeminiKeepsDeletedChatAccounting(deferMigration: false, keepCoverageCopy: true)
    }

    private func assertGeminiKeepsDeletedChatAccounting(
        deferMigration: Bool, keepCoverageCopy: Bool = false
    ) async throws {
        let telemetry = #"{"timestamp":"\#(stamp)","body":"gemini_cli.api_response","attributes":{"event.name":"gemini_cli.api_response","session.id":"covered","model":"gemini-2.5-flash","input_token_count":2000,"output_token_count":100,"prompt_id":"p"}}"#
        _ = try write([telemetry], to: ".gemini/telemetry.log")
        let chat = try write([
            #"{"sessionId":"covered","projectHash":"h"}"#,
            #"{"id":"m1","type":"gemini","timestamp":"\#(stamp)","model":"gemini-2.5-flash","tokens":{"input":1000,"output":100}}"#
        ], to: ".gemini/tmp/h/chats/session-1.jsonl")
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("GeminiCoverageRecovery")
        defer { try? FileManager.default.removeItem(at: directory) }
        let initial = try await scan(.gemini, sink: ledger)
        XCTAssertEqual(initial.allTimeTokens, 1_100)
        try FileManager.default.removeItem(at: chat)

        let legacy = CostUsageScanCache.legacyFileURL(homeDirectory: home.path, tool: .gemini)
        let sqlite = CostUsageScanCache.fileURL(homeDirectory: home.path, tool: .gemini)
        let legacyData = try JSONEncoder().encode(CostUsageScanCache.load(homeDirectory: home.path, tool: .gemini))
        if deferMigration {
            try FileManager.default.removeItem(at: sqlite)
            let witness = sqlite.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("scan-cache-gemini.seen")
            try FileManager.default.removeItem(at: witness)
            try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: false)
        } else {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(sqlite.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db, "UPDATE scan_header SET payload = X'FF'", nil, nil, nil), SQLITE_OK)
            if !keepCoverageCopy {
                XCTAssertEqual(sqlite3_exec(db, "DELETE FROM scan_gemini_coverage", nil, nil, nil), SQLITE_OK)
            }
        }

        let withheld = await CostUsageScanner.scan(tool: .gemini, homeDirectory: home.path, now: now, eventSink: ledger)
        if keepCoverageCopy {
            XCTAssertEqual(withheld?.allTimeTokens, 0)
            XCTAssertEqual(withheld?.scanCoverage?.isComplete, false)
        } else {
            XCTAssertNil(withheld?.allTimeTokens, "returning a snapshot would let telemetry inflate the max-merge")
            let complete = await ledger.quotaCapacityScanIsComplete(for: .gemini)
            XCTAssertFalse(complete)
        }
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.realTotalTokens, 1_100)

        if deferMigration {
            try FileManager.default.removeItem(at: legacy)
            try legacyData.write(to: legacy)
        } else if !keepCoverageCopy {
            let reopened = await CostUsageScanner.scan(tool: .gemini, homeDirectory: home.path, now: now, eventSink: ledger)
            XCTAssertNil(reopened?.allTimeTokens, "a repaired header cannot turn unknown coverage into empty coverage")
            XCTAssertEqual(CostUsageScanCache.recoveryWarnings(homeDirectory: home.path),
                           [.geminiCoverageLost, .historyEvidenceLost])
            // Restoring the independent checkpoint is enough to resume.
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(sqlite.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db,
                #"INSERT INTO scan_gemini_coverage VALUES (1, '["covered"]')"#,
                nil, nil, nil), SQLITE_OK)
        }
        let recovered = try await scan(.gemini, sink: ledger)
        XCTAssertEqual(recovered.allTimeTokens, 0)
    }

    // MARK: - Upgrade order and retention (#484)

    /// A pre-harness (schema 3) ledger upgrades in one open: the harness
    /// migration rebuilds the rollup table, and the columns this release
    /// adds are added after it, so totals and folding work at once.
    func testPreHarnessLedgerUpgradesWithEveryNewColumnInOneOpen() async throws {
        let directory = home.appendingPathComponent("legacy-ledger", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("usage_events.sqlite3")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let legacy = try XCTUnwrap(db)
        XCTAssertEqual(sqlite3_exec(legacy, """
            CREATE TABLE ledger_meta(key TEXT PRIMARY KEY, value TEXT);
            INSERT INTO ledger_meta VALUES('schema_version', '3');
            CREATE TABLE usage_events(
                id INTEGER PRIMARY KEY, tool TEXT NOT NULL, ts INTEGER NOT NULL, day TEXT NOT NULL,
                model TEXT NOT NULL, fresh_input INTEGER NOT NULL DEFAULT 0, output INTEGER NOT NULL DEFAULT 0,
                cache_read INTEGER NOT NULL DEFAULT 0, cache_creation INTEGER NOT NULL DEFAULT 0,
                cost_micros INTEGER, session_id TEXT, message_id TEXT, request_id TEXT, service_tier TEXT,
                is_sidechain INTEGER, path_role TEXT, source_key TEXT, dedupe_key TEXT NOT NULL UNIQUE
            );
            CREATE TABLE usage_daily_rollups(
                day TEXT NOT NULL, tool TEXT NOT NULL, model TEXT NOT NULL,
                requests INTEGER NOT NULL DEFAULT 0, fresh_input INTEGER NOT NULL DEFAULT 0,
                output INTEGER NOT NULL DEFAULT 0, cache_read INTEGER NOT NULL DEFAULT 0,
                cache_creation INTEGER NOT NULL DEFAULT 0, cost_micros INTEGER NOT NULL DEFAULT 0,
                unpriced INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(day, tool, model)
            );
            CREATE TABLE ingested_files(
                tool TEXT NOT NULL, file_key TEXT NOT NULL, mtime REAL NOT NULL, size INTEGER NOT NULL,
                PRIMARY KEY(tool, file_key)
            );
            INSERT INTO usage_daily_rollups(day, tool, model, requests, fresh_input)
                VALUES('2026-06-01', 'codex', 'gpt-5', 4, 400);
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(legacy)

        let ledger = try UsageEventLedger(url: url)
        let filter = UsageQueryFilter(range: DateInterval(
            start: Date(timeIntervalSince1970: 1_780_000_000), end: now
        ))
        let summary = try await ledger.summary(filter)
        XCTAssertEqual(summary.requests, 4)
        XCTAssertEqual(summary.failedRequests, 0)
        try await ledger.ingest(UsageLedgerFixtures.batch(
            tool: .grok, path: "/g/s/updates.jsonl", size: 1,
            events: [UsageLedgerFixtures.priced(CostUsageScanCache.ParsedEvent(
                date: now.addingTimeInterval(-40 * 86_400), model: "grok-build", input: 0, output: 0, cache: 0,
                messageId: "bad", requestStatus: .failed
            ), costUSD: 0)]
        ))
        try await ledger.rollupAndPrune(now: now, detailDays: 30, retentionDays: 0)
        let folded = try await ledger.summary(filter)
        XCTAssertEqual(folded.failedRequests, 1)
    }

    /// Retention removes a folded source's shares and a rebuild's staging
    /// for the days it removes, with the rollups.
    func testRetentionPrunesSourceSharesAndRebuildStaging() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("RetentionShares")
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = now.addingTimeInterval(-120 * 86_400)
        try await ledger.ingest(UsageEventFileBatch(
            tool: .mistralVibe, filePath: "/v/session_1/meta.json",
            mtime: Date(timeIntervalSince1970: 1_700_000_000), size: 1,
            events: [UsageLedgerFixtures.priced(UsageLedgerFixtures.event(date: old, model: "devstral", input: 10, output: 0))],
            sourceKey: "vibe-session-1"
        ))
        try await ledger.rollupAndPrune(now: now, detailDays: 30, retentionDays: 0)
        XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM usage_source_rollups"), [["1"]])
        try execute(directory, """
            INSERT INTO usage_rollup_rebuild(tool, source_key, day, harness, model) VALUES('grok', 's', '2020-01-01', 'grokBuild', 'g');
            INSERT INTO usage_rollup_rebuild_days(tool, source_key, day) VALUES('grok', 's', '2020-01-01');
            """)
        try await ledger.rollupAndPrune(now: now, detailDays: 30, retentionDays: 90)
        for table in ["usage_daily_rollups", "usage_source_rollups", "usage_rollup_rebuild", "usage_rollup_rebuild_days"] {
            XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM \(table)"), [["0"]], table)
        }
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
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(handle)))
    }
}

private actor CollectingSink: CostUsageEventSink {
    private(set) var events: [PricedUsageEvent] = []

    func consume(_ batch: UsageEventFileBatch) async {
        events.append(contentsOf: batch.events)
    }
}
