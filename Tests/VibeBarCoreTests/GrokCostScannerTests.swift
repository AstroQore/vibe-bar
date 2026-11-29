import XCTest
@testable import VibeBarCore

/// Grok stores each session as `~/.grok/sessions/<urlEncodedCwd>/
/// <sessionUUID>/updates.jsonl`, one ACP `session/update` per line. What a
/// turn cost is its `turn_completed` line's `usage`: the turn's own totals,
/// split per model in `modelUsage`, with Grok's own price in
/// `costUsdTicks` (1e-10 USD). `_meta.totalTokens` on the other lines is the
/// context size at that call, never usage.
final class GrokCostScannerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_779_434_500)

    private func makeTempHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarGrokScannerTests-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.chmodTree(url)
        try? FileManager.default.removeItem(at: url)
    }

    private func sessionDirectory(_ home: URL, cwd: String = "%2FUsers%2Fexample%2Fproject", id: String) -> URL {
        home.appendingPathComponent(".grok/sessions", isDirectory: true)
            .appendingPathComponent(cwd, isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
    }

    struct ModelUsage {
        var model: String
        var input: Int
        var cachedRead: Int = 0
        var cacheWrite: Int = 0
        var output: Int
        var reasoning: Int = 0
        var ticks: Int? = nil
    }

    /// A `turn_completed` line in the shape Grok CLI writes.
    private func turnCompleted(
        session: String, eventId: String?, at date: Date, models: [ModelUsage], perModel: Bool = true
    ) -> String {
        func counts(_ m: ModelUsage) -> String {
            var fields = [
                #""inputTokens":\#(m.input)"#, #""cachedReadTokens":\#(m.cachedRead)"#,
                #""cacheCreationTokens":\#(m.cacheWrite)"#, #""outputTokens":\#(m.output)"#,
                #""reasoningTokens":\#(m.reasoning)"#, #""totalTokens":\#(m.input + m.output)"#,
                #""modelCalls":1"#, #""apiDurationMs":900"#
            ]
            if let ticks = m.ticks { fields.append(#""costUsdTicks":\#(ticks)"#) }
            return "{" + fields.joined(separator: ",") + "}"
        }
        let total = ModelUsage(
            model: "",
            input: models.reduce(0) { $0 + $1.input },
            cachedRead: models.reduce(0) { $0 + $1.cachedRead },
            cacheWrite: models.reduce(0) { $0 + $1.cacheWrite },
            output: models.reduce(0) { $0 + $1.output },
            reasoning: models.reduce(0) { $0 + $1.reasoning },
            ticks: models.allSatisfy { $0.ticks != nil } ? models.reduce(0) { $0 + ($1.ticks ?? 0) } : nil
        )
        var usage = String(counts(total).dropLast())
        if perModel {
            let entries = models.map { #""\#($0.model)":\#(counts($0))"# }.joined(separator: ",")
            usage += #","modelUsage":{\#(entries)},"numTurns":1}"#
        } else {
            usage += "}"
        }
        let ms = Int64(date.timeIntervalSince1970 * 1000)
        let meta = eventId.map { #""eventId":"\#($0)","agentTimestampMs":\#(ms)"# } ?? #""agentTimestampMs":\#(ms)"#
        return #"{"method":"session/update","params":{"_meta":{\#(meta)},"sessionId":"\#(session)","update":{"prompt_id":"p","sessionUpdate":"turn_completed","stop_reason":"end_turn","usage":\#(usage)}},"timestamp":\#(Int64(date.timeIntervalSince1970))}"#
    }

    /// A tool-call line carrying the context-size field the old parser read.
    private func contextLine(session: String, at date: Date, contextTokens: Int) -> String {
        let ms = Int64(date.timeIntervalSince1970 * 1000)
        return #"{"method":"session/update","params":{"_meta":{"agentTimestampMs":\#(ms),"eventId":"ctx-\#(ms)","totalTokens":\#(contextTokens),"updateType":"ToolCall"},"sessionId":"\#(session)","update":{"sessionUpdate":"tool_call"}},"timestamp":\#(Int64(date.timeIntervalSince1970))}"#
    }

    @discardableResult
    private func writeSession(
        _ home: URL, cwd: String = "%2FUsers%2Fexample%2Fproject", id: String, lines: [String],
        summary: String? = nil
    ) throws -> URL {
        let dir = sessionDirectory(home, cwd: cwd, id: id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(
            to: dir.appendingPathComponent("updates.jsonl"), atomically: true, encoding: .utf8
        )
        if let summary {
            try summary.write(to: dir.appendingPathComponent("summary.json"), atomically: true, encoding: .utf8)
        }
        return dir
    }

    private func grokScan(_ home: URL, sink: (any CostUsageEventSink)? = nil) async throws -> CostSnapshot {
        let scanned = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: now, eventSink: sink)
        return try XCTUnwrap(scanned)
    }

    // MARK: - Discovery

    /// Discovery is a bounded depth-first walk that stops at the first
    /// directory holding a stream. A deeper entry beside a standard one is
    /// found too, and a session's own subdirectories are never sessions.
    func testMixedStandardAndDeeperLayoutsAreBothFound() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let at = now.addingTimeInterval(-3_600)
        try writeSession(home, cwd: "cwd-label", id: "standard-session", lines: [
            turnCompleted(session: "s1", eventId: "e1", at: at, models: [.init(model: "grok-build", input: 9_000, output: 1_000)])
        ])
        try writeSession(home, cwd: "cwd-label/archived", id: "migrated-session", lines: [
            turnCompleted(session: "s2", eventId: "e2", at: at, models: [.init(model: "grok-build", input: 29_000, output: 1_000)])
        ])
        try writeSession(home, cwd: "other-cwd/extra-level", id: "legacy-session", lines: [
            turnCompleted(session: "s3", eventId: "e3", at: at, models: [.init(model: "grok-build", input: 4_000, output: 1_000)])
        ])
        let noise = sessionDirectory(home, cwd: "cwd-label", id: "standard-session")
            .appendingPathComponent("attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: noise, withIntermediateDirectories: true)
        try turnCompleted(session: "x", eventId: "x", at: at, models: [.init(model: "grok-build", input: 1, output: 1)])
            .write(to: noise.appendingPathComponent("updates.jsonl"), atomically: true, encoding: .utf8)

        let snapshot = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: now)
        XCTAssertEqual(snapshot?.jsonlFilesFound, 3, "the standard entry and both deeper entries, and nothing inside a session")
        XCTAssertEqual(snapshot?.allTimeTokens, 45_000)
    }

    func testEmptyHomeProducesEmptySnapshot() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let snap = try await grokScan(home)
        XCTAssertEqual(snap.jsonlFilesFound, 0)
        XCTAssertEqual(snap.allTimeTokens, 0)
        XCTAssertEqual(snap.allTimeCostUSD, 0)
    }

    // MARK: - Counting

    /// One event per model of each turn, in the ledger's non-overlapping
    /// columns, priced at Grok's own `costUsdTicks`.
    func testTurnCompletedCountsPerModelWithCacheSplitAtReportedCost() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        try writeSession(home, id: "per-model", lines: [
            turnCompleted(session: "per-model", eventId: "turn-1", at: now.addingTimeInterval(-120), models: [
                .init(model: "grok-4.6-build", input: 100_000, cachedRead: 80_000, cacheWrite: 5_000,
                      output: 2_000, reasoning: 1_500, ticks: 1_234_500_000),
                .init(model: "grok-4-fast", input: 10_000, cachedRead: 0, output: 500, ticks: 20_000_000)
            ])
        ])
        let sink = CollectingGrokSink()
        let snap = try await grokScan(home, sink: sink)
        let events = await sink.events.sorted { $0.event.model < $1.event.model }
        XCTAssertEqual(events.map(\.event.model), ["grok-4-fast", "grok-4.6-build"])
        let build = try XCTUnwrap(events.last)
        XCTAssertEqual(build.event.input, 15_000, "prompt minus cache reads and writes")
        XCTAssertEqual(build.event.cache, 85_000, "reads + writes")
        XCTAssertEqual(build.event.cacheCreation, 5_000)
        XCTAssertEqual(build.event.output, 2_000, "reasoning is already inside output")
        XCTAssertEqual(build.event.messageId, "turn-1")
        XCTAssertEqual(build.event.harness, .grokBuild)
        XCTAssertEqual(build.costMicros, 123_450, "1_234_500_000 ticks = $0.12345")
        XCTAssertEqual(events.first?.costMicros, 2_000)
        // Totals: 102_000 + 10_500 tokens; cost is the reported sum.
        XCTAssertEqual(snap.allTimeTokens, 112_500)
        XCTAssertEqual(snap.allTimeCostUSD, 0.12545, accuracy: 1e-9)
    }

    /// No `costUsdTicks` (or zero): the price table prices the same tokens,
    /// a cache write as uncached input.
    func testMissingReportedCostFallsBackToPriceTable() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        try writeSession(home, id: "no-ticks", lines: [
            turnCompleted(session: "no-ticks", eventId: "t1", at: now.addingTimeInterval(-60), models: [
                .init(model: "grok-build", input: 1_000_000, cachedRead: 0, output: 1_000_000)
            ])
        ])
        let sink = CollectingGrokSink()
        let snap = try await grokScan(home, sink: sink)
        // grok-build is $1 / $2 per million.
        XCTAssertEqual(snap.allTimeCostUSD, 3.0, accuracy: 1e-9)
        let collected = await sink.events
        let event = try XCTUnwrap(collected.first)
        XCTAssertNil(event.event.reportedCostUSD)
        XCTAssertEqual(event.costMicros, 3_000_000)
    }

    /// A turn without `modelUsage` is the session's model, from
    /// `summary.json`.
    func testTurnWithoutModelUsageUsesTheSessionModel() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        try writeSession(home, id: "flat", lines: [
            turnCompleted(session: "flat", eventId: "t1", at: now.addingTimeInterval(-60),
                          models: [.init(model: "ignored", input: 7_000, output: 300, ticks: 10_000_000)],
                          perModel: false)
        ], summary: #"{"info":{"id":"flat","cwd":"/Users/example/project"},"created_at":"2026-05-20T10:00:00Z","current_model_id":"grok-4-fast"}"#)
        let snap = try await grokScan(home)
        XCTAssertEqual(snap.modelBreakdowns.map(\.modelName), ["grok-4-fast"])
        XCTAssertEqual(snap.allTimeTokens, 7_300)
        XCTAssertEqual(snap.allTimeCostUSD, 0.001, accuracy: 1e-12)
    }

    /// The same turn written twice counts once; two models of one turn are
    /// two events, not a duplicate.
    func testRepeatedEventIdCountsOnce() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let line = turnCompleted(session: "dup", eventId: "same", at: now.addingTimeInterval(-60), models: [
            .init(model: "grok-build", input: 1_000, output: 100),
            .init(model: "grok-4-fast", input: 2_000, output: 200)
        ])
        try writeSession(home, id: "dup", lines: [line, line])
        let snap = try await grokScan(home)
        XCTAssertEqual(snap.allTimeTokens, 3_300)
    }

    /// The context size rises, falls back on compaction and rises again;
    /// none of it is usage. A `turn_completed` without `_meta.totalTokens`
    /// is no zero snapshot that makes the next line count the context again.
    func testContextSizeNeverAffectsCounts() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let t = now.addingTimeInterval(-600)
        try writeSession(home, id: "compacting", lines: [
            contextLine(session: "c", at: t, contextTokens: 398_927),
            turnCompleted(session: "c", eventId: "t1", at: t.addingTimeInterval(1), models: [
                .init(model: "grok-build", input: 400_000, cachedRead: 390_000, output: 1_000)
            ]),
            contextLine(session: "c", at: t.addingTimeInterval(2), contextTokens: 31_442),
            contextLine(session: "c", at: t.addingTimeInterval(3), contextTokens: 52_000),
            turnCompleted(session: "c", eventId: "t2", at: t.addingTimeInterval(4), models: [
                .init(model: "grok-build", input: 52_000, cachedRead: 30_000, output: 500)
            ]),
            contextLine(session: "c", at: t.addingTimeInterval(5), contextTokens: 60_000)
        ])
        let snap = try await grokScan(home)
        XCTAssertEqual(snap.allTimeTokens, 401_000 + 52_500)
        XCTAssertEqual(snap.jsonlFilesFound, 1)
    }

    /// A session with only context-size lines and errored turns (no
    /// `usage`) counts nothing — the old reader made up a usage for it.
    func testLogWithoutUsageCountsNothing() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let t = now.addingTimeInterval(-600)
        try writeSession(home, id: "errored", lines: [
            contextLine(session: "e", at: t, contextTokens: 12_000),
            #"{"method":"session/update","params":{"_meta":{"agentTimestampMs":\#(Int64(t.timeIntervalSince1970 * 1000) + 1),"eventId":"err"},"sessionId":"e","update":{"sessionUpdate":"turn_completed","stop_reason":"error","agent_result":"x"}},"timestamp":\#(Int64(t.timeIntervalSince1970))}"#
        ])
        let snap = try await grokScan(home)
        XCTAssertEqual(snap.allTimeTokens, 0)
    }

    /// A fork starts with a copy of its source's lines; only its own turns
    /// (written from its `created_at` on) count in it.
    func testForkCountsOnlyItsOwnTurns() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let t1 = Date(timeIntervalSince1970: 1_779_430_000)
        let t2 = t1.addingTimeInterval(600)
        let forkedAt = t2.addingTimeInterval(60.5)
        let t3 = forkedAt.addingTimeInterval(60)
        let first = turnCompleted(session: "parent", eventId: "p1", at: t1, models: [.init(model: "grok-build", input: 1_000, output: 10)])
        let second = turnCompleted(session: "parent", eventId: "p2", at: t2, models: [.init(model: "grok-build", input: 2_000, output: 20)])
        try writeSession(home, id: "parent", lines: [first, second])
        // The fork's copy re-stamps nothing but its session id.
        func copied(_ line: String, id: String) -> String {
            line.replacingOccurrences(of: #""eventId":"p"#, with: #""eventId":"\#(id)-p"#)
                .replacingOccurrences(of: #""sessionId":"parent""#, with: #""sessionId":"fork""#)
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        try writeSession(home, id: "fork", lines: [
            copied(first, id: "f"), copied(second, id: "f"),
            turnCompleted(session: "fork", eventId: "f3", at: t3, models: [.init(model: "grok-build", input: 4_000, output: 40)])
        ], summary: #"{"info":{"id":"fork","cwd":"/Users/example/project"},"created_at":"\#(iso.string(from: forkedAt))","parent_session_id":"parent","current_model_id":"grok-build"}"#)

        let snap = try await grokScan(home)
        XCTAssertEqual(snap.allTimeTokens, 1_010 + 2_020 + 4_040)
    }

    /// A file that cannot be read is not cached as empty and does not reach
    /// the ledger; the pass reports itself incomplete.
    func testUnreadableSessionIsNotCachedEmpty() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let dir = try writeSession(home, id: "locked", lines: [
            turnCompleted(session: "locked", eventId: "t1", at: now.addingTimeInterval(-60), models: [
                .init(model: "grok-build", input: 5_000, output: 50)
            ])
        ])
        let file = dir.appendingPathComponent("updates.jsonl")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        let sink = CollectingGrokSink()
        let blocked = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: now, eventSink: sink)
        XCTAssertEqual(blocked?.scanCoverage?.isComplete, false)
        let batches = await sink.batches
        XCTAssertEqual(batches, 0)
        let finished = await sink.finished
        XCTAssertEqual(finished.map(\.complete), [false])
        XCTAssertTrue(CostUsageScanCache.load(homeDirectory: home.path, tool: .grok).entries.isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let readable = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: now)
        XCTAssertEqual(readable?.scanCoverage?.isComplete, true)
        XCTAssertEqual(readable?.scanCoverage?.coveredDays,
                       [Calendar(identifier: .gregorian).startOfDay(for: now.addingTimeInterval(-60))])
        XCTAssertEqual(readable?.allTimeTokens, 5_050)
    }

    /// A cache cooked by the context-size reader (no parser version) is not
    /// replayed: every session is read again once, and the version stamped.
    func testParserVersionBumpReplaysEveryCachedSession() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let dir = try writeSession(home, id: "cached", lines: [
            turnCompleted(session: "cached", eventId: "t1", at: now.addingTimeInterval(-60), models: [
                .init(model: "grok-build", input: 900, output: 100)
            ])
        ])
        // The first scan stores the fingerprint; then rewind the cache to
        // what the old reader left under that same fingerprint.
        _ = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: now)
        var cache = CostUsageScanCache.load(homeDirectory: home.path, tool: .grok)
        let entry = try XCTUnwrap(cache.entries.values.first)
        var stale = CostUsageScanCache(parserVersion: nil)
        stale.store([CostUsageScanCache.ParsedEvent(
            date: now.addingTimeInterval(-60), model: "grok-build", input: 280_000, output: 120_000, cache: 0
        )], for: dir.appendingPathComponent("updates.jsonl").path, mtime: entry.mtime, size: entry.size)
        stale.save(homeDirectory: home.path, tool: .grok)

        let snap = try await grokScan(home)
        XCTAssertEqual(snap.allTimeTokens, 1_000)
        cache = CostUsageScanCache.load(homeDirectory: home.path, tool: .grok)
        XCTAssertEqual(cache.parserVersion, CostUsageScanner.grokParserVersion)
    }

    func testCacheReusesEventsWhenFingerprintMatches() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        try writeSession(home, id: "warm", lines: [
            turnCompleted(session: "warm", eventId: "t1", at: now.addingTimeInterval(-60), models: [
                .init(model: "grok-build", input: 4_000, output: 1_000, ticks: 50_000_000)
            ])
        ])
        let first = try await grokScan(home)
        let second = try await grokScan(home)
        XCTAssertEqual(first.allTimeTokens, second.allTimeTokens)
        XCTAssertEqual(second.allTimeCostUSD, 0.005, accuracy: 1e-12, "the reported cost survives the cache")
    }

    func testGrokPricingAtPublishedRates() throws {
        // grok-build is published at $1 / $2 per million tokens.
        let oneMillionInput = try XCTUnwrap(CostUsagePricing.grokCostUSD(
            model: "grok-build", inputTokens: 1_000_000, cachedInputTokens: 0, outputTokens: 0
        ))
        XCTAssertEqual(oneMillionInput, 1.0, accuracy: 1e-9)
        let oneMillionOutput = try XCTUnwrap(CostUsagePricing.grokCostUSD(
            model: "grok-build", inputTokens: 0, cachedInputTokens: 0, outputTokens: 1_000_000
        ))
        XCTAssertEqual(oneMillionOutput, 2.0, accuracy: 1e-9)
        // grok-4 fast variant: $0.20 / $0.50 per Mtok.
        let fastInput = try XCTUnwrap(CostUsagePricing.grokCostUSD(
            model: "grok-4-fast", inputTokens: 1_000_000, cachedInputTokens: 0, outputTokens: 0
        ))
        XCTAssertEqual(fastInput, 0.2, accuracy: 1e-9)
    }

    /// A fork with no creation metadata whose path sorts first, appearing
    /// after its source was counted, does not take the shared turn: the
    /// session created first keeps it, so the source's unchanged file (which
    /// the ledger never re-ingests) and the fork never both hold it.
    func testLaterSessionNeverTakesATurnAlreadyCounted() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("GrokOwnership")
        defer { try? FileManager.default.removeItem(at: directory) }
        let turn = turnCompleted(session: "shared", eventId: "shared-turn", at: now.addingTimeInterval(-600), models: [
            .init(model: "grok-build", input: 1_000, output: 100)
        ])
        let original = try writeSession(home, id: "z-original", lines: [turn])
        try FileManager.default.setAttributes(
            [.creationDate: now.addingTimeInterval(-700)],
            ofItemAtPath: original.appendingPathComponent("updates.jsonl").path
        )
        _ = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: now, eventSink: ledger)

        let fork = try writeSession(home, id: "a-restored", lines: [turn])
        try FileManager.default.setAttributes(
            [.creationDate: now.addingTimeInterval(-60)],
            ofItemAtPath: fork.appendingPathComponent("updates.jsonl").path
        )
        let snap = try await grokScan(home, sink: ledger)
        XCTAssertEqual(snap.allTimeTokens, 1_100)
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.realTotalTokens, 1_100)
    }

    // MARK: - Ledger

    /// End to end: a session that grows keeps one row per turn and model,
    /// rows keep their ids, and the reported cost is never repriced.
    func testLedgerKeepsOneRowPerTurnAcrossRescansAndNeverRepricesReportedCost() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("GrokLedger")
        defer { try? FileManager.default.removeItem(at: directory) }
        let turn1 = turnCompleted(session: "grow", eventId: "t1", at: now.addingTimeInterval(-300), models: [
            .init(model: "grok-build", input: 1_000, output: 100, ticks: 30_000_000)
        ])
        try writeSession(home, id: "grow", lines: [turn1])
        _ = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: now, eventSink: ledger)
        let filter = UsageLedgerFixtures.wideFilter(around: now)
        let firstPage = try await ledger.requestPage(filter, pageSize: 10)
        let firstID = try XCTUnwrap(firstPage.rows.first?.id)

        try writeSession(home, id: "grow", lines: [
            contextLine(session: "grow", at: now.addingTimeInterval(-310), contextTokens: 9_999),
            turn1,
            turnCompleted(session: "grow", eventId: "t2", at: now.addingTimeInterval(-200), models: [
                .init(model: "grok-build", input: 2_000, output: 200, ticks: 60_000_000)
            ])
        ])
        _ = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: now, eventSink: ledger)
        let summary = try await ledger.summary(filter)
        XCTAssertEqual(summary.requests, 2)
        XCTAssertEqual(summary.realTotalTokens, 3_300)
        XCTAssertEqual(summary.costMicros, 9_000)
        let page = try await ledger.requestPage(filter, pageSize: 10)
        XCTAssertTrue(page.rows.contains { $0.id == firstID }, "the unchanged turn keeps its row")

        _ = try await ledger.prepareForPricingRevision("grok-reported-\(UUID().uuidString)")
        let repriced = try await ledger.summary(filter)
        XCTAssertEqual(repriced.costMicros, 9_000)
    }
}

private actor CollectingGrokSink: CostUsageEventSink {
    private(set) var events: [PricedUsageEvent] = []
    private(set) var batches = 0
    private(set) var finished: [(tool: ToolType, complete: Bool)] = []

    func consume(_ batch: UsageEventFileBatch) async {
        batches += 1
        events.append(contentsOf: batch.events)
    }

    func scanPassFinished(tool: ToolType, complete: Bool) async {
        finished.append((tool, complete))
    }
}

private extension FileManager {
    /// Restore permissions so a test's temp tree can always be removed.
    func chmodTree(_ url: URL) throws {
        guard let enumerator = enumerator(at: url, includingPropertiesForKeys: nil) else { return }
        for case let item as URL in enumerator {
            try? setAttributes([.posixPermissions: 0o755], ofItemAtPath: item.path)
        }
    }
}
