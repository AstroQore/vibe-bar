import XCTest
import SQLite3
@testable import VibeBarCore

/// Codex's `token_count.info.total_token_usage` is a *thread* counter, not a
/// per-file one (issue #460). These cover how the cost scan turns it into
/// per-request usage, how a corrected parse replaces what an older one
/// stored in the scan cache and the request ledger, and how the cost
/// history's recent Codex days are corrected once.
///
/// Every fixture is synthetic JSONL under a temporary home.
final class CodexThreadCounterTests: XCTestCase {
    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private let now = Date(timeIntervalSince1970: 1_762_339_200)

    // MARK: - Fixtures

    private actor CapturingSink: CostUsageEventSink {
        private(set) var batches: [UsageEventFileBatch] = []
        func consume(_ batch: UsageEventFileBatch) async { batches.append(batch) }
        func events() -> [CostUsageScanCache.ParsedEvent] {
            batches.sorted { $0.filePath < $1.filePath }.flatMap { $0.events.map(\.event) }
        }
    }

    private struct Usage {
        var input: Int
        var cached: Int = 0
        var output: Int = 0

        var json: String {
            #"{"input_tokens":\#(input),"cached_input_tokens":\#(cached),"output_tokens":\#(output)}"#
        }
    }

    private func makeHome(_ label: String) throws -> (home: URL, sessions: URL) {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarCodexThreadCounter\(label)-\(UUID().uuidString)", isDirectory: true)
        let sessions = home.appendingPathComponent(".codex/sessions/2025/11/05", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        return (home, sessions)
    }

    private func stamp(_ date: Date) -> String { Self.isoFormatter.string(from: date) }

    private func meta(_ at: Date, id: String, extra: String = "") -> String {
        let fields = #""id":"\#(id)","originator":"codex_cli_rs","cwd":"/Users/example/project-a""# + extra
        return #"{"timestamp":"\#(stamp(at))","type":"session_meta","payload":{\#(fields)}}"#
    }

    private func turnContext(_ at: Date, model: String = "gpt-5", tier: String? = nil) -> String {
        let tierField = tier.map { #","service_tier":"\#($0)""# } ?? ""
        return #"{"timestamp":"\#(stamp(at))","type":"turn_context","payload":{"model":"\#(model)"\#(tierField)}}"#
    }

    private func tokenCount(
        _ at: Date,
        total: Usage?,
        last: Usage?,
        ordinal: Int? = nil,
        limitID: String? = nil
    ) -> String {
        var info: [String] = []
        if let total { info.append(#""total_token_usage":\#(total.json)"#) }
        if let last { info.append(#""last_token_usage":\#(last.json)"#) }
        let ordinalField = ordinal.map { #""ordinal":\#($0),"# } ?? ""
        let limits = limitID.map { #","rate_limits":{"limit_id":"\#($0)"}"# } ?? ""
        return #"{"timestamp":"\#(stamp(at))",\#(ordinalField)"type":"event_msg","payload":{"type":"token_count","info":{\#(info.joined(separator: ","))}\#(limits)}}"#
    }

    private func write(_ lines: [String], to url: URL) throws {
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private func scan(_ home: URL, sink: CapturingSink? = nil) async throws -> CostSnapshot {
        let snapshot = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: sink)
        return try XCTUnwrap(snapshot)
    }

    private func tokens(_ events: [CostUsageScanCache.ParsedEvent]) -> [Int] {
        events.map { $0.input + $0.cache + $0.output }
    }

    // MARK: - Resume into a new rollout (#460)

    /// The issue's own regression: the first rollout ends at 1,000 input;
    /// the thread is resumed in a second rollout whose first `token_count`
    /// reports a cumulative 1,050 for a 50-token request. That hour gains
    /// 50, and the thread totals 1,050 — not 2,050.
    func testResumedThreadInANewRolloutAddsOnlyItsOwnRequest() async throws {
        let (home, sessions) = try makeHome("Resume")
        defer { try? FileManager.default.removeItem(at: home) }
        let start = now.addingTimeInterval(-5 * 3_600)
        let resumed = start.addingTimeInterval(2 * 3_600)
        try write([
            meta(start, id: "thread-1"),
            turnContext(start),
            tokenCount(start.addingTimeInterval(10), total: Usage(input: 1_000), last: Usage(input: 1_000))
        ], to: sessions.appendingPathComponent("rollout-2025-11-05T00-00-00-thread-1.jsonl"))
        try write([
            meta(resumed, id: "thread-1"),
            turnContext(resumed),
            tokenCount(resumed.addingTimeInterval(10), total: Usage(input: 1_050), last: Usage(input: 50))
        ], to: sessions.appendingPathComponent("rollout-2025-11-05T02-00-00-thread-1.jsonl"))

        let sink = CapturingSink()
        let snapshot = try await scan(home, sink: sink)

        XCTAssertEqual(snapshot.allTimeTokens, 1_050)
        let events = await sink.events()
        XCTAssertEqual(tokens(events), [1_000, 50])
        let resumedHour = Calendar.current.dateInterval(of: .hour, for: resumed.addingTimeInterval(10))!
        let inResumedHour = events.filter { resumedHour.contains($0.date) }
        XCTAssertEqual(tokens(inResumedHour), [50])
    }

    /// The resumed request's cached and output parts come from its own
    /// `last_token_usage` too, and Codex's `input_tokens` still includes the
    /// cached part (fresh input = input − cached).
    func testResumedRequestSplitsInputCacheAndOutputFromItsOwnUsage() async throws {
        let (home, sessions) = try makeHome("ResumeSplit")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        try write([
            meta(at, id: "thread-2"),
            turnContext(at, tier: "Fast"),
            tokenCount(
                at.addingTimeInterval(5),
                total: Usage(input: 1_050, cached: 600, output: 70),
                last: Usage(input: 50, cached: 20, output: 5)
            )
        ], to: sessions.appendingPathComponent("rollout-resumed.jsonl"))

        let sink = CapturingSink()
        _ = try await scan(home, sink: sink)
        let captured = await sink.events()
        let event = try XCTUnwrap(captured.first)
        XCTAssertEqual(event.input, 30)
        XCTAssertEqual(event.cache, 20)
        XCTAssertEqual(event.output, 5)
        XCTAssertEqual(event.serviceTier, "fast", "the turn's tier still applies")
    }

    /// Request timing still comes from the lines around the request.
    func testResumedRequestKeepsItsTiming() async throws {
        let (home, sessions) = try makeHome("ResumeTiming")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        func line(_ offset: Double, _ type: String, _ payload: String) -> String {
            #"{"timestamp":"\#(stamp(at.addingTimeInterval(offset)))","type":"\#(type)","payload":\#(payload)}"#
        }
        try write([
            meta(at, id: "thread-3"),
            line(0.5, "response_item", #"{"type":"message","id":"m1","role":"user","content":[]}"#),
            turnContext(at.addingTimeInterval(0.6)),
            line(2.0, "response_item", #"{"type":"reasoning","id":"r1","summary":[]}"#),
            line(4.0, "response_item", #"{"type":"message","id":"m2","role":"assistant","content":[]}"#),
            tokenCount(at.addingTimeInterval(4.1), total: Usage(input: 9_000, output: 400), last: Usage(input: 900, output: 40))
        ], to: sessions.appendingPathComponent("rollout-timing.jsonl"))

        let sink = CapturingSink()
        _ = try await scan(home, sink: sink)
        let captured = await sink.events()
        let event = try XCTUnwrap(captured.first)
        XCTAssertEqual(event.input + event.output, 940)
        XCTAssertNotNil(event.requestStartedAt)
        XCTAssertNotNil(event.completedAt)
    }

    /// A rollout without `last_token_usage` has only the counter. Its first
    /// snapshot counts in full — a fresh thread's first request.
    func testFirstSnapshotWithoutLastUsageCountsTheWholeTotal() async throws {
        let (home, sessions) = try makeHome("NoLast")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        try write([
            meta(at, id: "thread-4"),
            tokenCount(at.addingTimeInterval(1), total: Usage(input: 700, output: 30), last: nil),
            tokenCount(at.addingTimeInterval(2), total: Usage(input: 900, output: 50), last: nil)
        ], to: sessions.appendingPathComponent("rollout-nolast.jsonl"))

        let sink = CapturingSink()
        let snapshot = try await scan(home, sink: sink)
        let captured = await sink.events()
        XCTAssertEqual(tokens(captured), [730, 220])
        XCTAssertEqual(snapshot.allTimeTokens, 950)
    }

    // MARK: - Per-request usage vs. the counter

    /// `last_token_usage` wins over the counter's growth: snapshots from
    /// different rate-limit lanes can advance the counter by more than the
    /// request used.
    func testLastUsageIsPreferredOverTheCounterGrowth() async throws {
        let (home, sessions) = try makeHome("PreferLast")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        try write([
            meta(at, id: "thread-5"),
            tokenCount(at.addingTimeInterval(1), total: Usage(input: 1_000), last: Usage(input: 1_000)),
            tokenCount(at.addingTimeInterval(2), total: Usage(input: 3_000), last: Usage(input: 500))
        ], to: sessions.appendingPathComponent("rollout-lanes.jsonl"))

        let sink = CapturingSink()
        _ = try await scan(home, sink: sink)
        let captured = await sink.events()
        XCTAssertEqual(tokens(captured), [1_000, 500])
    }

    /// A re-sent snapshot is not a request: an identical total adds nothing,
    /// and neither does a signature repeated by the same rate-limit lane
    /// after another lane's snapshot came in between.
    func testResentSnapshotsAreCountedOnce() async throws {
        let (home, sessions) = try makeHome("Resent")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        let first = (total: Usage(input: 1_000, output: 10), last: Usage(input: 1_000, output: 10))
        let second = (total: Usage(input: 1_400, output: 20), last: Usage(input: 400, output: 10))
        try write([
            meta(at, id: "thread-6"),
            tokenCount(at.addingTimeInterval(1), total: first.total, last: first.last, limitID: "codex"),
            tokenCount(at.addingTimeInterval(2), total: first.total, last: first.last, limitID: "codex"),
            tokenCount(at.addingTimeInterval(3), total: second.total, last: second.last, limitID: "codex_other"),
            tokenCount(at.addingTimeInterval(4), total: first.total, last: first.last, limitID: "codex"),
            tokenCount(at.addingTimeInterval(5), total: second.total, last: second.last, limitID: "codex_other")
        ], to: sessions.appendingPathComponent("rollout-resent.jsonl"))

        let sink = CapturingSink()
        let snapshot = try await scan(home, sink: sink)
        let captured = await sink.events()
        XCTAssertEqual(tokens(captured), [1_010, 410])
        XCTAssertEqual(snapshot.allTimeTokens, 1_420)
    }

    /// A counter that went backwards (a new context) does not hide the
    /// request that follows: it is read from its own usage, or, without
    /// one, from the new counter value. Nothing goes negative.
    func testCounterResetCountsTheRequestAfterIt() async throws {
        let (home, sessions) = try makeHome("Reset")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        try write([
            meta(at, id: "thread-7"),
            tokenCount(at.addingTimeInterval(1), total: Usage(input: 1_000), last: Usage(input: 1_000)),
            tokenCount(at.addingTimeInterval(2), total: Usage(input: 1_500), last: Usage(input: 500)),
            tokenCount(at.addingTimeInterval(3), total: Usage(input: 400), last: Usage(input: 400)),
            tokenCount(at.addingTimeInterval(4), total: Usage(input: 700), last: Usage(input: 300))
        ], to: sessions.appendingPathComponent("rollout-reset.jsonl"))
        try write([
            meta(at, id: "thread-8"),
            tokenCount(at.addingTimeInterval(1), total: Usage(input: 1_000), last: nil),
            tokenCount(at.addingTimeInterval(2), total: Usage(input: 1_500), last: nil),
            tokenCount(at.addingTimeInterval(3), total: Usage(input: 400), last: nil),
            tokenCount(at.addingTimeInterval(4), total: Usage(input: 700), last: nil)
        ], to: sessions.appendingPathComponent("rollout-reset-nolast.jsonl"))

        let sink = CapturingSink()
        _ = try await scan(home, sink: sink)
        let events = await sink.events()
        XCTAssertEqual(tokens(events), [1_000, 500, 400, 300, 1_000, 500, 400, 300])
        XCTAssertTrue(events.allSatisfy { $0.input >= 0 && $0.cache >= 0 && $0.output >= 0 })
    }

    func testTrackerRules() {
        typealias T = CostUsageScanner.CodexTotals
        var tracker = CostUsageScanner.CodexUsageTracker()
        // First snapshot with a history-carrying counter: its own usage.
        XCTAssertEqual(tracker.delta(total: T(input: 5_000, cached: 0, output: 0),
                                     last: T(input: 100, cached: 0, output: 0), source: nil),
                       T(input: 100, cached: 0, output: 0))
        // An all-zero `last` while the counter advanced keeps the growth.
        XCTAssertEqual(tracker.delta(total: T(input: 5_300, cached: 0, output: 0),
                                     last: T(input: 0, cached: 0, output: 0), source: nil),
                       T(input: 300, cached: 0, output: 0))
        // Same total again: nothing.
        XCTAssertEqual(tracker.delta(total: T(input: 5_300, cached: 0, output: 0),
                                     last: T(input: 300, cached: 0, output: 0), source: nil),
                       CostUsageScanner.CodexUsageTracker.zero)
        // Only per-request usage, no counter.
        XCTAssertEqual(tracker.delta(total: nil, last: T(input: 7, cached: 0, output: 1), source: nil),
                       T(input: 7, cached: 0, output: 1))
    }

    // MARK: - Forks and inherited history

    /// A fork that references its parent through `history_base` starts its
    /// counter at the parent's total; only its own requests count.
    func testForkCountsOnlyItsOwnRequests() async throws {
        let (home, sessions) = try makeHome("Fork")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        try write([
            meta(at, id: "fork-1", extra: #","forked_from_id":"parent-1","history_base":{"thread_id":"parent-1","end_ordinal_exclusive":40,"end_byte_offset":9000}"#),
            turnContext(at),
            tokenCount(at.addingTimeInterval(1), total: Usage(input: 12_000), last: Usage(input: 300)),
            tokenCount(at.addingTimeInterval(2), total: Usage(input: 12_500), last: Usage(input: 500))
        ], to: sessions.appendingPathComponent("rollout-fork.jsonl"))

        let sink = CapturingSink()
        let snapshot = try await scan(home, sink: sink)
        let captured = await sink.events()
        XCTAssertEqual(tokens(captured), [300, 500])
        XCTAssertEqual(snapshot.allTimeTokens, 800)
    }

    /// A thread-spawned subagent's rollout begins with a copy of its
    /// parent's lines, below `subagent_history_start_ordinal`. Those are a
    /// baseline only — even its own snapshot without `last` grows from it.
    func testSubagentCopiedParentHistoryIsOnlyABaseline() async throws {
        let (home, sessions) = try makeHome("Subagent")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        try write([
            meta(at, id: "child-1", extra: #","source":{"subagent":{"thread_spawn":{"parent_thread_id":"parent-2"}}},"subagent_history_start_ordinal":10"#),
            tokenCount(at.addingTimeInterval(1), total: Usage(input: 1_000), last: Usage(input: 1_000), ordinal: 1),
            tokenCount(at.addingTimeInterval(2), total: Usage(input: 2_000), last: Usage(input: 1_000), ordinal: 2),
            tokenCount(at.addingTimeInterval(3), total: Usage(input: 2_300), last: Usage(input: 300), ordinal: 11),
            tokenCount(at.addingTimeInterval(4), total: Usage(input: 2_400), last: nil, ordinal: 12)
        ], to: sessions.appendingPathComponent("rollout-subagent.jsonl"))

        let sink = CapturingSink()
        _ = try await scan(home, sink: sink)
        let captured = await sink.events()
        XCTAssertEqual(tokens(captured), [300, 100])
    }

    /// Guardian reviewers carry the same ordinal field with another meaning
    /// and are never cut: their requests count, each from its own usage.
    func testGuardianRolloutIsNeverCut() async throws {
        let (home, sessions) = try makeHome("Guardian")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        try write([
            meta(at, id: "guardian-1", extra: #","source":{"subagent":{"other":"guardian"}},"thread_source":"guardian_review","subagent_history_start_ordinal":99"#),
            tokenCount(at.addingTimeInterval(1), total: Usage(input: 5_000), last: Usage(input: 200), ordinal: 1),
            tokenCount(at.addingTimeInterval(2), total: Usage(input: 5_250), last: Usage(input: 250), ordinal: 2)
        ], to: sessions.appendingPathComponent("rollout-guardian.jsonl"))

        let sink = CapturingSink()
        _ = try await scan(home, sink: sink)
        let captured = await sink.events()
        XCTAssertEqual(tokens(captured), [200, 250])
    }

    // MARK: - Compressed rollouts

    func testCompressedResumedRolloutIsReadTheSameWay() async throws {
        let (home, sessions) = try makeHome("ResumeZst")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        let rollout = sessions.appendingPathComponent("rollout-resumed.jsonl")
        try write([
            meta(at, id: "thread-9"),
            tokenCount(at.addingTimeInterval(1), total: Usage(input: 1_050), last: Usage(input: 50)),
            tokenCount(at.addingTimeInterval(2), total: Usage(input: 1_150), last: Usage(input: 100))
        ], to: rollout)
        let plain = try await scan(home)
        _ = try ZstdRawFrame.compressInPlace(rollout)

        let sink = CapturingSink()
        let compressed = try await scan(home, sink: sink)
        XCTAssertEqual(plain.allTimeTokens, 150)
        XCTAssertEqual(compressed.allTimeTokens, 150)
        XCTAssertEqual(compressed.jsonlFilesFound, 1)
    }

    // MARK: - Scan cache replay

    private func inflatedCache(fingerprintOf rollout: URL, version: Int?) throws -> CostUsageScanCache {
        let values = try rollout.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let inflated = CostUsageScanCache.ParsedEvent(
            date: now.addingTimeInterval(-3_590), model: "gpt-5", input: 1_000_050, output: 0, cache: 0
        )
        return CostUsageScanCache(
            entries: [
                CostUsageScanCache.entryKey(for: CodexRolloutFile.canonicalPath(rollout.path)):
                    CostUsageScanCache.FileEntry(
                        mtime: try XCTUnwrap(values.contentModificationDate),
                        size: Int64(try XCTUnwrap(values.fileSize)),
                        events: [inflated]
                    )
            ],
            codexParserVersion: version
        )
    }

    /// A cache cooked by the old parser holds the inflated request under a
    /// still-matching fingerprint. The first scan re-reads the rollout
    /// anyway, stores the corrected events and stamps the parser version;
    /// a stamped cache is replayed as before.
    func testOlderParserCacheIsReparsedOnceAndThenReused() async throws {
        let (home, sessions) = try makeHome("CacheBump")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        let rollout = sessions.appendingPathComponent("rollout-resumed.jsonl")
        try write([
            meta(at, id: "thread-10"),
            tokenCount(at.addingTimeInterval(10), total: Usage(input: 1_000_050), last: Usage(input: 50))
        ], to: rollout)

        try inflatedCache(fingerprintOf: rollout, version: nil).save(homeDirectory: home.path, tool: .codex)
        let corrected = try await scan(home)
        XCTAssertEqual(corrected.allTimeTokens, 50)
        let reloaded = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        XCTAssertEqual(reloaded.codexParserVersion, CostUsageScanner.codexParserVersion)
        XCTAssertEqual(reloaded.entries.values.first?.events.map(\.input), [50])

        // A cache already at both current versions is trusted: proven by
        // planting a wrong value under the live fingerprint.
        // (Keyed exactly as the scan stored it: the temporary directory
        // may be enumerated through its resolved `/private` path.)
        let (key, entry) = try XCTUnwrap(reloaded.entries.first)
        let planted = CostUsageScanCache.ParsedEvent(
            date: at.addingTimeInterval(10), model: "gpt-5", input: 1_000_050, output: 0, cache: 0
        )
        CostUsageScanCache(
            entries: [key: CostUsageScanCache.FileEntry(
                mtime: entry.mtime, size: entry.size, events: [planted], usageParserVersion: entry.usageParserVersion
            )],
            codexParserVersion: CostUsageScanner.codexParserVersion
        ).save(homeDirectory: home.path, tool: .codex)
        CostUsageScanCacheStore.shared.forget()
        let replayed = try await scan(home)
        XCTAssertEqual(replayed.allTimeTokens, 1_000_050)
    }

    /// A rollout that cannot be read during the forced re-parse keeps its
    /// old entry, so the version must not be stamped yet.
    func testUnreadableRolloutLeavesTheParserVersionUnstamped() async throws {
        let (home, sessions) = try makeHome("CacheUnreadable")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sessions.appendingPathComponent("rollout-locked.jsonl").path)
            try? FileManager.default.removeItem(at: home)
        }
        let at = now.addingTimeInterval(-3_600)
        let rollout = sessions.appendingPathComponent("rollout-locked.jsonl")
        try write([
            meta(at, id: "thread-11"),
            tokenCount(at.addingTimeInterval(10), total: Usage(input: 1_000_050), last: Usage(input: 50))
        ], to: rollout)
        try inflatedCache(fingerprintOf: rollout, version: nil).save(homeDirectory: home.path, tool: .codex)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: rollout.path)
        guard !FileManager.default.isReadableFile(atPath: rollout.path) else {
            throw XCTSkip("running with privileges that read a mode-000 file")
        }

        let incomplete = try await scan(home)
        let reloaded = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        XCTAssertNil(reloaded.codexParserVersion)
        XCTAssertEqual(incomplete.scanCoverage?.isComplete, false,
                       "the cost history must not take this pass as the complete re-derivation")
    }

    /// A rollout mixing snapshots that carry only `last` with ones that
    /// carry only the counter: the request counted from its `last` moves the
    /// baseline, so the next counter step is not counted on top of it.
    func testLastOnlySnapshotMovesTheCounterBaseline() async throws {
        let (home, sessions) = try makeHome("MixedShapes")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        try write([
            meta(at, id: "thread-13"),
            tokenCount(at.addingTimeInterval(1), total: Usage(input: 100), last: nil),
            tokenCount(at.addingTimeInterval(2), total: nil, last: Usage(input: 50)),
            tokenCount(at.addingTimeInterval(3), total: Usage(input: 200), last: nil)
        ], to: sessions.appendingPathComponent("rollout-mixed.jsonl"))

        let sink = CapturingSink()
        let snapshot = try await scan(home, sink: sink)
        let captured = await sink.events()
        XCTAssertEqual(tokens(captured), [100, 50, 50])
        XCTAssertEqual(snapshot.allTimeTokens, 200)
    }

    // MARK: - Scan coverage

    func testRolloutFileNameStartIsParsedInLocalTime() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        let start = try XCTUnwrap(CostUsageScanner.CodexScanCoverageRecorder.rolloutStart(
            fileName: "rollout-2025-11-05T07-08-09-0199aaaa-bbbb-cccc-dddd-eeeeffff0000.jsonl.zst",
            calendar: calendar
        ))
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: start)
        XCTAssertEqual([parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second],
                       [2025, 11, 5, 7, 8, 9])
        XCTAssertNil(CostUsageScanner.CodexScanCoverageRecorder.rolloutStart(fileName: "rollout-resumed.jsonl", calendar: calendar))
        XCTAssertNil(CostUsageScanner.CodexScanCoverageRecorder.rolloutStart(fileName: "session.jsonl", calendar: calendar))
    }

    /// A rollout whose only snapshot is an inherited thread total with an
    /// all-zero `last` yields no request, so its day is absent from the
    /// daily series — but the scan says it read a file for that day, from
    /// the rollout's start (its name) through its last write, and that it
    /// read everything.
    func testCompleteScanReportsTheDaysOfEveryRolloutItRead() async throws {
        let (home, sessions) = try makeHome("Coverage")
        defer { try? FileManager.default.removeItem(at: home) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        let today = calendar.startOfDay(for: now)
        let started = try XCTUnwrap(calendar.date(byAdding: .hour, value: 10, to: try XCTUnwrap(calendar.date(byAdding: .day, value: -5, to: today))))
        let lastWrite = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: started))
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: started)
        let name = String(format: "rollout-%04d-%02d-%02dT%02d-%02d-%02d-thread-14.jsonl",
                          parts.year!, parts.month!, parts.day!, parts.hour!, parts.minute!, parts.second!)
        let rollout = sessions.appendingPathComponent(name)
        try write([
            meta(started, id: "thread-14"),
            tokenCount(started.addingTimeInterval(5), total: Usage(input: 4_000_000), last: Usage(input: 0))
        ], to: rollout)
        try FileManager.default.setAttributes([.modificationDate: lastWrite], ofItemAtPath: rollout.path)

        let sink = CapturingSink()
        let snapshot = try await scan(home, sink: sink)
        let captured = await sink.events()
        XCTAssertTrue(captured.isEmpty)
        XCTAssertTrue(snapshot.dailyHistory.isEmpty)
        let coverage = try XCTUnwrap(snapshot.scanCoverage)
        XCTAssertTrue(coverage.isComplete)
        XCTAssertEqual(coverage.coveredDays, [calendar.startOfDay(for: started), calendar.startOfDay(for: lastWrite)])
    }

    // MARK: - Request ledger

    /// The same case on the ledger side: the re-read rollout produces no
    /// rows at all, and its old inflated row goes with the empty batch.
    func testRolloutThatNowYieldsNoRequestsLosesItsRows() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("CodexEmptyBatch")
        defer { try? FileManager.default.removeItem(at: directory) }
        try await ledger.ingest(UsageLedgerFixtures.batch(size: 100, events: [
            UsageLedgerFixtures.priced(UsageLedgerFixtures.event(date: now.addingTimeInterval(-3_600), input: 4_000_000, output: 0))
        ]))
        try await ledger.ingest(UsageLedgerFixtures.batch(size: 200, events: []))
        XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM usage_events"), [["0"]])
        XCTAssertEqual(try ledgerRows(directory, "SELECT size FROM ingested_files WHERE tool = 'codex'"), [["200"]])
    }

    private func ledgerRows(_ directory: URL, _ sql: String) throws -> [[String]] {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("usage_events.sqlite3").path, &db), SQLITE_OK)
        let handle = try XCTUnwrap(db)
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle, sql, -1, &statement, nil), SQLITE_OK)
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
        sqlite3_busy_timeout(handle, 5_000)
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
    }

    /// A re-read rollout replaces its rows: the request whose tokens changed
    /// does not stay beside its corrected copy, and the unchanged request
    /// keeps its row id.
    func testReingestedRolloutReplacesItsRowsInsteadOfAppending() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("CodexReplace")
        defer { try? FileManager.default.removeItem(at: directory) }
        let filter = UsageLedgerFixtures.wideFilter(around: now)
        let first = now.addingTimeInterval(-7_200)
        let second = now.addingTimeInterval(-3_600)
        let unchanged = UsageLedgerFixtures.event(date: first, input: 1_000, output: 0)

        try await ledger.ingest(UsageLedgerFixtures.batch(size: 100, events: [
            UsageLedgerFixtures.priced(unchanged),
            UsageLedgerFixtures.priced(UsageLedgerFixtures.event(date: second, input: 1_050, output: 0))
        ]))
        let idBefore = try ledgerRows(directory, "SELECT id FROM usage_events WHERE fresh_input = 1000")
        try await ledger.ingest(UsageLedgerFixtures.batch(size: 200, events: [
            UsageLedgerFixtures.priced(unchanged),
            UsageLedgerFixtures.priced(UsageLedgerFixtures.event(date: second, input: 50, output: 0))
        ]))

        let summary = try await ledger.summary(filter)
        XCTAssertEqual(summary.requests, 2)
        XCTAssertEqual(summary.realTotalTokens, 1_050)
        XCTAssertEqual(try ledgerRows(directory, "SELECT id FROM usage_events WHERE fresh_input = 1000"), idBefore)
        // Every Codex row names the rollout it came from.
        XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM usage_events WHERE tool = 'codex' AND source_key IS NULL"), [["0"]])
    }

    /// Another rollout's rows, and other providers' rows, are not touched
    /// by a rollout's replacement.
    func testReplacementIsScopedToOneRollout() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("CodexReplaceScope")
        defer { try? FileManager.default.removeItem(at: directory) }
        let at = now.addingTimeInterval(-3_600)
        try await ledger.ingest(UsageLedgerFixtures.batch(
            path: "/Users/example/.codex/sessions/rollout-a.jsonl", size: 100,
            events: [UsageLedgerFixtures.priced(UsageLedgerFixtures.event(date: at, input: 111, output: 0))]
        ))
        try await ledger.ingest(UsageLedgerFixtures.batch(
            tool: .gemini, path: "/Users/example/.gemini/telemetry.log", size: 100,
            events: [UsageLedgerFixtures.priced(UsageLedgerFixtures.event(date: at, input: 222, output: 0))]
        ))
        try await ledger.ingest(UsageLedgerFixtures.batch(
            path: "/Users/example/.codex/sessions/rollout-b.jsonl", size: 100,
            events: [UsageLedgerFixtures.priced(UsageLedgerFixtures.event(date: at, input: 333, output: 0))]
        ))
        try await ledger.ingest(UsageLedgerFixtures.batch(
            path: "/Users/example/.codex/sessions/rollout-b.jsonl", size: 200,
            events: [UsageLedgerFixtures.priced(UsageLedgerFixtures.event(date: at, input: 44, output: 0))]
        ))

        let rows = try ledgerRows(directory, "SELECT tool, fresh_input FROM usage_events ORDER BY fresh_input")
        XCTAssertEqual(rows, [["codex", "44"], ["codex", "111"], ["gemini", "222"]])
        // Gemini is replaced per source too, by its own file: untouched here.
        XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM usage_events WHERE tool = 'gemini' AND source_key IS NOT NULL"), [["1"]])
    }

    /// Rows stored before Codex rows carried their rollout's key cannot be
    /// matched to a rollout. They are dropped once — with the rollouts'
    /// ingest fingerprints, so the next scan re-derives them — and never
    /// again; other providers' rows stay.
    func testLegacyCodexRowsAreReingestedExactlyOnce() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("CodexLegacy")
        defer { try? FileManager.default.removeItem(at: directory) }
        let at = now.addingTimeInterval(-3_600)
        let codexBatch = UsageLedgerFixtures.batch(size: 100, events: [
            UsageLedgerFixtures.priced(UsageLedgerFixtures.event(date: at, input: 1_000_050, output: 0))
        ])
        try await ledger.ingest(codexBatch)
        try await ledger.ingest(UsageLedgerFixtures.batch(
            tool: .claude, path: "/Users/example/.claude/projects/p/s.jsonl", size: 100,
            events: [UsageLedgerFixtures.priced(UsageLedgerFixtures.event(
                date: at, input: 7, output: 0, sessionId: "s", messageId: "m", requestId: "r", sourceKey: "claude-source"
            ))]
        ))
        // Rewind to the pre-fix shape.
        try execute(directory, """
            UPDATE usage_events SET source_key = NULL WHERE tool = 'codex';
            DELETE FROM ledger_meta WHERE key = '\(UsageEventLedger.codexThreadCounterReingestKey)';
            """)

        let url = directory.appendingPathComponent("usage_events.sqlite3")
        let reopened = try UsageEventLedger(url: url)
        try await reopened.reingestCodexForThreadCounterIfNeeded()
        XCTAssertEqual(try ledgerRows(directory, "SELECT tool FROM usage_events"), [["claude"]])
        XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM ingested_files WHERE tool = 'codex'"), [["0"]])
        XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM ingested_files WHERE tool = 'claude'"), [["1"]])

        // The unchanged fingerprint is no longer a reason to skip: the
        // corrected parse lands.
        try await reopened.ingest(UsageLedgerFixtures.batch(size: 100, events: [
            UsageLedgerFixtures.priced(UsageLedgerFixtures.event(date: at, input: 50, output: 0))
        ]))
        XCTAssertEqual(
            try ledgerRows(directory, "SELECT fresh_input FROM usage_events WHERE tool = 'codex'"),
            [["50"]]
        )

        // Marked: a later open never drops rows again.
        try execute(directory, "UPDATE usage_events SET source_key = NULL WHERE tool = 'codex'")
        let third = try UsageEventLedger(url: url)
        try await third.reingestCodexForThreadCounterIfNeeded()
        XCTAssertEqual(try ledgerRows(directory, "SELECT COUNT(*) FROM usage_events WHERE tool = 'codex'"), [["1"]])
    }

    /// End to end: an old-parser cache and ledger rows for a resumed
    /// rollout are both corrected by one scan.
    func testScanAfterUpgradeCorrectsTheLedger() async throws {
        let (home, sessions) = try makeHome("ScanLedger")
        defer { try? FileManager.default.removeItem(at: home) }
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("CodexScanLedger")
        defer { try? FileManager.default.removeItem(at: directory) }
        let at = now.addingTimeInterval(-3_600)
        let rollout = sessions.appendingPathComponent("rollout-resumed.jsonl")
        try write([
            meta(at, id: "thread-12"),
            tokenCount(at.addingTimeInterval(10), total: Usage(input: 1_000_050), last: Usage(input: 50))
        ], to: rollout)
        // What the old parser left behind: an inflated cache entry, and the
        // same inflated request ingested under the live fingerprint.
        try inflatedCache(fingerprintOf: rollout, version: nil).save(homeDirectory: home.path, tool: .codex)
        let values = try rollout.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        try await ledger.ingest(UsageEventFileBatch(
            tool: .codex, filePath: rollout.path,
            mtime: try XCTUnwrap(values.contentModificationDate), size: Int64(try XCTUnwrap(values.fileSize)),
            events: [UsageLedgerFixtures.priced(CostUsageScanCache.ParsedEvent(
                date: at.addingTimeInterval(10), model: "gpt-5", input: 1_000_050, output: 0, cache: 0
            ))]
        ))
        try execute(directory, """
            UPDATE usage_events SET source_key = NULL;
            DELETE FROM ledger_meta WHERE key = '\(UsageEventLedger.codexThreadCounterReingestKey)';
            """)
        let upgraded = try UsageEventLedger(url: directory.appendingPathComponent("usage_events.sqlite3"))

        _ = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: upgraded)

        let summary = try await upgraded.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.realTotalTokens, 50)
    }
}
