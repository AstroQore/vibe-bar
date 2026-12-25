import XCTest
import SQLite3
@testable import VibeBarCore

/// Three usage-ledger gaps, each with synthetic logs under a temporary home:
///
/// - a Codex auto-review (guardian) request that only its parent thread
///   logged (`raw_response_completed`), counted once with the guardian
///   rollout's own copy whatever order the two files are read in;
/// - a compacted rollout without usage records, whose carried-in snapshot
///   is not a request of its own;
/// - Claude Code's model calls (`subagents/model-calls/calls.jsonl.record`),
///   which no transcript records.
final class UsageLedgerAccuracyTests: XCTestCase {
    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private let now = Date(timeIntervalSince1970: 1_762_339_200)

    private func stamp(_ date: Date) -> String { Self.isoFormatter.string(from: date) }

    private actor CapturingSink: CostUsageEventSink {
        private(set) var batches: [UsageEventFileBatch] = []
        func consume(_ batch: UsageEventFileBatch) async { batches.append(batch) }
        func batch(named name: String) -> UsageEventFileBatch? {
            batches.first { URL(fileURLWithPath: $0.filePath).lastPathComponent == name }
        }
        func events() -> [CostUsageScanCache.ParsedEvent] {
            batches.sorted { $0.filePath < $1.filePath }.flatMap { $0.events.map(\.event) }
        }
    }

    private func makeHome(_ label: String) throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarLedgerAccuracy\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func write(_ lines: [String], to url: URL, modified: Date? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
    }

    private func rows(_ directory: URL, _ sql: String) throws -> [[String]] {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("usage_events.sqlite3").path, &db), SQLITE_OK)
        let handle = try XCTUnwrap(db)
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle, sql, -1, &statement, nil), SQLITE_OK)
        let query = try XCTUnwrap(statement)
        defer { sqlite3_finalize(query) }
        var result: [[String]] = []
        while sqlite3_step(query) == SQLITE_ROW {
            result.append((0..<sqlite3_column_count(query)).map { column in
                sqlite3_column_text(query, column).map { String(cString: $0) } ?? "NULL"
            })
        }
        return result
    }

    // MARK: - Codex fixtures

    private func codexMeta(_ at: Date, id: String, guardian: Bool = false) -> String {
        let source = guardian ? #","source":{"subagent":{"other":"guardian"}},"thread_source":"guardian_review""# : ""
        return #"{"timestamp":"\#(stamp(at))","type":"session_meta","payload":{"id":"\#(id)","originator":"codex_cli_rs","cwd":"/Users/example/project-a"\#(source)}}"#
    }

    private func taskStarted(_ at: Date) -> String {
        #"{"timestamp":"\#(stamp(at))","type":"event_msg","payload":{"type":"task_started"}}"#
    }

    private func turnContext(_ at: Date, model: String) -> String {
        #"{"timestamp":"\#(stamp(at))","type":"turn_context","payload":{"model":"\#(model)"}}"#
    }

    private func usageJSON(input: Int, cached: Int, output: Int) -> String {
        #"{"input_tokens":\#(input),"cached_input_tokens":\#(cached),"cache_write_input_tokens":0,"output_tokens":\#(output),"reasoning_output_tokens":0,"total_tokens":\#(input + output)}"#
    }

    private func rawResponse(
        _ at: Date, responseID: String, input: Int, cached: Int, output: Int,
        model: String = "codex-auto-review", incomplete: Bool = false, guardian: Bool = true
    ) -> String {
        let guardianField = guardian
            ? #""guardian":{"parent_turn_id":"turn-parent-1","model":"\#(model)","incomplete_error":\#(incomplete)},"#
            : ""
        return #"{"timestamp":"\#(stamp(at))","type":"event_msg","payload":{"type":"raw_response_completed","response_id":"\#(responseID)",\#(guardianField)"token_usage":\#(usageJSON(input: input, cached: cached, output: output)),"usage_metadata":null}}"#
    }

    private func usageRecord(_ at: Date, responseID: String, input: Int, cached: Int, output: Int) -> String {
        #"{"timestamp":"\#(stamp(at))","type":"token_usage_record","payload":{"response_id":"\#(responseID)","model":"codex-auto-review","usage":\#(usageJSON(input: input, cached: cached, output: output))}}"#
    }

    private func tokenCount(_ at: Date, totalInput: Int, input: Int, cached: Int = 0, output: Int = 0) -> String {
        #"{"timestamp":"\#(stamp(at))","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":\#(usageJSON(input: totalInput, cached: cached, output: output)),"last_token_usage":\#(usageJSON(input: input, cached: cached, output: output))}}}"#
    }

    private func sessionsDirectory(_ home: URL) -> URL {
        home.appendingPathComponent(".codex/sessions/2025/11/05", isDirectory: true)
    }

    /// A parent thread with one request of its own and two auto-reviews:
    /// `resp-shared` (also in the guardian rollout) and `resp-parent-only`.
    private func parentRollout(_ at: Date, extraReview: Bool = false) -> [String] {
        var lines = [
            codexMeta(at, id: "thread-parent"),
            taskStarted(at.addingTimeInterval(1)),
            turnContext(at.addingTimeInterval(2), model: "gpt-5"),
            rawResponse(at.addingTimeInterval(5), responseID: "resp-shared", input: 13_000, cached: 5_000, output: 200),
            rawResponse(at.addingTimeInterval(8), responseID: "resp-parent-only", input: 14_000, cached: 13_000, output: 70),
            tokenCount(at.addingTimeInterval(10), totalInput: 2_000, input: 2_000, output: 100)
        ]
        if extraReview {
            lines.append(rawResponse(at.addingTimeInterval(20), responseID: "resp-later", input: 15_000, cached: 14_000, output: 90))
        }
        return lines
    }

    private func guardianRollout(_ at: Date) -> [String] {
        [
            codexMeta(at, id: "thread-guardian", guardian: true),
            taskStarted(at.addingTimeInterval(1)),
            turnContext(at.addingTimeInterval(2), model: "codex-auto-review"),
            usageRecord(at.addingTimeInterval(5), responseID: "resp-shared", input: 13_000, cached: 5_000, output: 200)
        ]
    }

    private let parentName = "rollout-2025-11-05T00-00-00-thread-parent.jsonl"
    private let guardianName = "rollout-2025-11-05T00-00-01-thread-guardian.jsonl"

    // MARK: - L1: auto-review requests the parent logged

    func testParentLoggedAutoReviewIsCountedWithItsOwnUsage() async throws {
        let home = try makeHome("ParentCopy")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        try write(parentRollout(at) + [
            rawResponse(at.addingTimeInterval(11), responseID: "resp-errored", input: 9_000, cached: 0, output: 5, incomplete: true),
            rawResponse(at.addingTimeInterval(12), responseID: "resp-empty", input: 0, cached: 0, output: 0),
            rawResponse(at.addingTimeInterval(13), responseID: "resp-plain", input: 7_000, cached: 0, output: 7, guardian: false)
        ], to: sessionsDirectory(home).appendingPathComponent(parentName))

        let sink = CapturingSink()
        let snapshot = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: sink)
        let events = await sink.events()

        let reviews = events.filter { $0.model == "codex-auto-review" }
        XCTAssertEqual(reviews.map { $0.nativeIdentity?.ids ?? [] }, [["resp-shared"], ["resp-parent-only"]])
        let first = try XCTUnwrap(reviews.first)
        XCTAssertEqual(first.input, 8_000)   // fresh = input − cached
        XCTAssertEqual(first.cache, 5_000)
        XCTAssertEqual(first.output, 200)
        XCTAssertEqual(first.pathRole, .parent)
        XCTAssertEqual(first.nativeSessionId, "thread-parent")
        // The parent's own request still counts once, as before.
        XCTAssertEqual(events.filter { $0.model == "gpt-5" }.map(\.input), [2_000])
        XCTAssertEqual(events.count, 3)
        XCTAssertEqual(snapshot?.allTimeTokens, 2_100 + 13_200 + 14_070)
    }

    /// Both files in one pass, with each read first in turn; then each
    /// arriving in a later pass; then the parent growing afterwards. The
    /// shared response is always one row, and the guardian's own copy.
    func testSharedAutoReviewIsOneRowInEveryReadOrder() async throws {
        enum Order: CaseIterable { case samePassParentFirst, samePassGuardianFirst, parentPassFirst, guardianPassFirst }
        for order in Order.allCases {
            let home = try makeHome("Order")
            defer { try? FileManager.default.removeItem(at: home) }
            let (ledger, directory) = try UsageLedgerFixtures.makeLedger("GuardianOrder")
            defer { try? FileManager.default.removeItem(at: directory) }
            let at = now.addingTimeInterval(-3_600)
            let parent = sessionsDirectory(home).appendingPathComponent(parentName)
            let guardian = sessionsDirectory(home).appendingPathComponent(guardianName)
            // The scan reads the most recently written rollout first.
            let older = now.addingTimeInterval(-600), newer = now.addingTimeInterval(-300)
            switch order {
            case .samePassParentFirst:
                try write(parentRollout(at), to: parent, modified: newer)
                try write(guardianRollout(at), to: guardian, modified: older)
            case .samePassGuardianFirst:
                try write(parentRollout(at), to: parent, modified: older)
                try write(guardianRollout(at), to: guardian, modified: newer)
            case .parentPassFirst:
                try write(parentRollout(at), to: parent, modified: older)
                _ = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
                try write(guardianRollout(at), to: guardian, modified: newer)
            case .guardianPassFirst:
                try write(guardianRollout(at), to: guardian, modified: older)
                _ = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
                try write(parentRollout(at), to: parent, modified: newer)
            }
            _ = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
            try assertOneRowPerResponse(directory, ledger: ledger, order: "\(order)")

            // An incremental re-read of a grown parent leaves it so.
            try write(parentRollout(at, extraReview: true), to: parent, modified: now.addingTimeInterval(-60))
            _ = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
            try assertOneRowPerResponse(directory, ledger: ledger, order: "\(order) + grown parent", extra: 1)
        }
    }

    private func assertOneRowPerResponse(
        _ directory: URL, ledger: UsageEventLedger, order: String, extra: Int = 0
    ) throws {
        let reviews = try rows(directory, """
            SELECT native_identity, COALESCE(path_role, 'NULL'), native_session_id, fresh_input, cache_read, output
              FROM usage_events WHERE model = 'codex-auto-review' ORDER BY ts
            """)
        XCTAssertEqual(reviews.count, 2 + extra, order)
        XCTAssertEqual(reviews.first?[1], "subagent", "the guardian's own copy wins (\(order))")
        XCTAssertEqual(reviews.first?[2], "thread-guardian", order)
        XCTAssertEqual(Array(reviews.first?[3...] ?? []), ["8000", "5000", "200"], order)
        XCTAssertEqual(reviews.dropFirst().first?[1], "parent", order)
        XCTAssertEqual(reviews.dropFirst().first?[2], "thread-parent", order)
        XCTAssertEqual(try rows(directory, "SELECT COUNT(*) FROM usage_events WHERE model = 'gpt-5'"), [["1"]], order)
        XCTAssertEqual(
            try rows(directory, "SELECT COUNT(DISTINCT native_identity) = COUNT(*) FROM usage_events WHERE native_identity IS NOT NULL"),
            [["1"]], order
        )
    }

    /// The parent runs on the priority tier, so its copy of the shared
    /// review is priced differently from the guardian's own. Whichever
    /// rollout the pass reads first, the snapshot counts the copy the
    /// ledger keeps, and the two agree on the bill.
    func testSnapshotCountsTheLedgersCopyOfASharedReviewInEitherReadOrder() async throws {
        var costs: [Double] = []
        for parentFirst in [true, false] {
            let home = try makeHome("SnapshotOrder")
            defer { try? FileManager.default.removeItem(at: home) }
            let (ledger, directory) = try UsageLedgerFixtures.makeLedger("SnapshotOrder")
            defer { try? FileManager.default.removeItem(at: directory) }
            let at = now.addingTimeInterval(-3_600)
            var parent = parentRollout(at)
            parent.insert(#"{"timestamp":"\#(stamp(at.addingTimeInterval(3)))","type":"turn_context","payload":{"model":"gpt-5","service_tier":"priority"}}"#,
                          at: 3)
            let older = now.addingTimeInterval(-600), newer = now.addingTimeInterval(-300)
            try write(parent, to: sessionsDirectory(home).appendingPathComponent(parentName),
                      modified: parentFirst ? newer : older)
            try write(guardianRollout(at), to: sessionsDirectory(home).appendingPathComponent(guardianName),
                      modified: parentFirst ? older : newer)

            // A cold pass and a replay from the scan cache read the same.
            for pass in ["cold", "cached"] {
                let snapshot = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
                let cost = try XCTUnwrap(snapshot?.allTimeCostUSD)
                let micros = try rows(directory, "SELECT SUM(cost_micros) FROM usage_events")
                let ledgerCost = try XCTUnwrap(Double(try XCTUnwrap(micros.first?.first))) / 1_000_000
                XCTAssertEqual(cost, ledgerCost, accuracy: 1e-5, "parent first: \(parentFirst), \(pass)")
                XCTAssertEqual(snapshot?.allTimeTokens, 2_100 + 13_200 + 14_070, "parent first: \(parentFirst), \(pass)")
                costs.append(cost)
            }
        }
        XCTAssertEqual(Set(costs.map { ($0 * 1e9).rounded() }).count, 1, "one bill in every order: \(costs)")
    }

    /// The ledger rule on its own, below the scanner: the parent's copy
    /// never replaces the guardian's, and the guardian's always replaces
    /// the parent's.
    func testLedgerKeepsTheGuardianCopyWhicheverArrivesFirst() async throws {
        func review(_ role: CostUsageScanCache.PathRole, source: String, tier: String?) -> PricedUsageEvent {
            UsageLedgerFixtures.priced(CostUsageScanCache.ParsedEvent(
                date: now.addingTimeInterval(-3_600), model: "codex-auto-review", input: 8_000, output: 200, cache: 5_000,
                pathRole: role, sourceKey: source, serviceTier: tier,
                nativeIdentity: UsageNativeIdentity("response", "resp-x"),
                nativeSessionId: role == .parent ? "thread-parent" : "thread-guardian"
            ))
        }
        let parent = UsageLedgerFixtures.batch(path: "/Users/example/.codex/sessions/p.jsonl", size: 1,
                                               events: [review(.parent, source: "a-parent", tier: nil)])
        let guardian = UsageLedgerFixtures.batch(path: "/Users/example/.codex/sessions/g.jsonl", size: 1,
                                                 events: [review(.subagent, source: "z-guardian", tier: "priority")])
        for batches in [[parent, guardian], [guardian, parent]] {
            let (ledger, directory) = try UsageLedgerFixtures.makeLedger("GuardianRule")
            defer { try? FileManager.default.removeItem(at: directory) }
            for batch in batches { try await ledger.ingest(batch) }
            XCTAssertEqual(
                try rows(directory, "SELECT path_role, source_key, service_tier, native_session_id FROM usage_events"),
                [["subagent", "z-guardian", "priority", "thread-guardian"]]
            )
        }
    }

    /// The thread's own requests keep the keys they had before the
    /// auto-review copies were counted: the copies follow them in the
    /// batch instead of being sorted in among them by date.
    func testGuardianCopiesLeaveTheThreadsOwnRowKeysUnchanged() async throws {
        let home = try makeHome("StableKeys")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        let parent = sessionsDirectory(home).appendingPathComponent(parentName)
        func ownKeys(withCopies: Bool, modified: Date) async throws -> [[String]] {
            var lines = [
                codexMeta(at, id: "thread-parent"),
                taskStarted(at.addingTimeInterval(1)),
                turnContext(at.addingTimeInterval(2), model: "gpt-5"),
                tokenCount(at.addingTimeInterval(3), totalInput: 1_000, input: 1_000, output: 10)
            ]
            if withCopies {
                lines.append(rawResponse(at.addingTimeInterval(5), responseID: "resp-a", input: 13_000, cached: 5_000, output: 200))
                lines.append(rawResponse(at.addingTimeInterval(8), responseID: "resp-b", input: 14_000, cached: 13_000, output: 70))
            }
            lines.append(tokenCount(at.addingTimeInterval(10), totalInput: 3_000, input: 2_000, output: 20))
            lines.append(tokenCount(at.addingTimeInterval(12), totalInput: 6_000, input: 3_000, output: 30))
            try write(lines, to: parent, modified: modified)
            let (ledger, directory) = try UsageLedgerFixtures.makeLedger("StableKeys")
            defer { try? FileManager.default.removeItem(at: directory) }
            _ = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
            let reviews = try rows(directory, "SELECT COUNT(*) FROM usage_events WHERE model = 'codex-auto-review'")
            XCTAssertEqual(reviews, [[withCopies ? "2" : "0"]])
            return try rows(directory, "SELECT dedupe_key, id FROM usage_events WHERE model = 'gpt-5' ORDER BY ts")
        }
        let without = try await ownKeys(withCopies: false, modified: now.addingTimeInterval(-600))
        let with = try await ownKeys(withCopies: true, modified: now.addingTimeInterval(-300))
        XCTAssertEqual(without.count, 3)
        XCTAssertEqual(with, without)
    }

    // MARK: - L2: compacted rollout without usage records

    func testCompactedRolloutWithoutRecordsDropsItsCarriedInSnapshot() async throws {
        let home = try makeHome("Compacted")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        try write([
            codexMeta(at, id: "thread-compacted", guardian: true),
            #"{"timestamp":"\#(stamp(at))","type":"compacted","payload":{"message":"","latest_token_usage_record":null}}"#,
            turnContext(at.addingTimeInterval(1), model: "codex-auto-review"),
            tokenCount(at.addingTimeInterval(2), totalInput: 35_000_000, input: 119_000, cached: 98_000, output: 142),
            taskStarted(at.addingTimeInterval(3)),
            #"{"timestamp":"\#(stamp(at.addingTimeInterval(4)))","type":"event_msg","payload":{"type":"turn_aborted"}}"#
        ], to: sessionsDirectory(home).appendingPathComponent("rollout-compacted.jsonl"))

        let sink = CapturingSink()
        let snapshot = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: sink)
        let events = await sink.events()
        XCTAssertEqual(events.count, 0)
        XCTAssertEqual(snapshot?.allTimeTokens, 0)
    }

    /// The older format — `token_count`s only, the first one after the
    /// turn started — is counted as before, as is a rollout in which no
    /// turn ever started.
    func testRolloutWithoutRecordsStillCountsItsOwnSnapshots() async throws {
        let home = try makeHome("Legacy")
        defer { try? FileManager.default.removeItem(at: home) }
        let at = now.addingTimeInterval(-3_600)
        try write([
            codexMeta(at, id: "thread-legacy"),
            taskStarted(at.addingTimeInterval(1)),
            turnContext(at.addingTimeInterval(2), model: "gpt-5"),
            tokenCount(at.addingTimeInterval(3), totalInput: 1_000, input: 1_000),
            tokenCount(at.addingTimeInterval(4), totalInput: 1_500, input: 500)
        ], to: sessionsDirectory(home).appendingPathComponent("rollout-legacy.jsonl"))
        try write([
            codexMeta(at, id: "thread-oldest"),
            turnContext(at.addingTimeInterval(2), model: "gpt-5"),
            tokenCount(at.addingTimeInterval(3), totalInput: 300, input: 300)
        ], to: sessionsDirectory(home).appendingPathComponent("rollout-oldest.jsonl"))

        let sink = CapturingSink()
        _ = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: sink)
        let legacy = await sink.batch(named: "rollout-legacy.jsonl")
        let oldest = await sink.batch(named: "rollout-oldest.jsonl")
        XCTAssertEqual(legacy?.events.map(\.event.input), [1_000, 500])
        XCTAssertEqual(oldest?.events.map(\.event.input), [300])
    }

    func testMergeDropsPreTurnSnapshotsWithoutRecordsOnlyWhenATurnStarted() {
        var carried = CostUsageScanner.CodexEvent(date: now, model: "gpt-5", delta: .init(input: 9, cached: 0, output: 1))
        carried.beforeFirstTurn = true
        XCTAssertEqual(CostUsageScanner.codexMergeUsage(records: [], snapshots: [carried], fileStartedTurn: true).count, 0)
        XCTAssertEqual(CostUsageScanner.codexMergeUsage(records: [], snapshots: [carried], fileStartedTurn: false).count, 1)
    }

    // MARK: - L3: Claude Code model calls

    private func claudeSent(_ at: Date, model: String, session: String) -> String {
        #"{"parentUuid":null,"isSidechain":true,"agentId":"model-calls","attachment":{"type":"model_call","source":"compact","sent":{"model":"\#(model)","max_tokens":1000}},"type":"attachment","uuid":"u-sent","timestamp":"\#(stamp(at))","cwd":"/Users/example/project-b","sessionId":"\#(session)"}"#
    }

    private func claudePrompt(_ at: Date, session: String) -> String {
        #"{"parentUuid":"u-sent","isSidechain":true,"agentId":"model-calls","type":"user","message":{"role":"user","content":"synthetic"},"isMeta":true,"uuid":"u-user","timestamp":"\#(stamp(at))","sessionId":"\#(session)"}"#
    }

    private func claudeCame(_ at: Date, requestID: String?, session: String, aborted: Bool = false, usage: String?) -> String {
        var fields: [String] = []
        if let requestID { fields.append(#""requestId":"\#(requestID)""#) }
        fields.append(#""isAborted":\#(aborted)"#)
        fields.append(#""isAnswered":\#(!aborted)"#)
        if let usage { fields.append(#""stop_reason":"end_turn","usage":\#(usage)"#) }
        return #"{"parentUuid":"u-user","isSidechain":true,"agentId":"model-calls","attachment":{"type":"model_call","source":"compact","came":{\#(fields.joined(separator: ","))}},"type":"attachment","uuid":"u-came","timestamp":"\#(stamp(at))","cwd":"/Users/example/project-b","sessionId":"\#(session)"}"#
    }

    private let compactUsage = #"{"input_tokens":1800,"cache_creation_input_tokens":400,"cache_read_input_tokens":290000,"output_tokens":7700,"service_tier":"standard","cache_creation":{"ephemeral_1h_input_tokens":300,"ephemeral_5m_input_tokens":100},"speed":"fast"}"#

    private func modelCallsFile(_ home: URL, session: String) -> URL {
        home.appendingPathComponent(".claude/projects/-Users-example-project-b/\(session)/subagents/model-calls/calls.jsonl.record")
    }

    func testClaudeModelCallsAreCountedAsRequestsOfTheirSession() async throws {
        let home = try makeHome("ModelCalls")
        defer { try? FileManager.default.removeItem(at: home) }
        let session = "session-main-1"
        let at = now.addingTimeInterval(-3_600)
        let calls = modelCallsFile(home, session: session)
        try write([
            claudeSent(at, model: "claude-opus-4-5", session: session),
            claudePrompt(at, session: session),
            claudeCame(at.addingTimeInterval(70), requestID: "req-compact-1", session: session, usage: compactUsage),
            // Aborted, and one that came back without a request id: no usage.
            claudeSent(at.addingTimeInterval(100), model: "claude-opus-4-5", session: session),
            claudeCame(at.addingTimeInterval(101), requestID: "req-aborted", session: session, aborted: true, usage: nil),
            claudeSent(at.addingTimeInterval(200), model: "claude-opus-4-5", session: session),
            claudeCame(at.addingTimeInterval(201), requestID: nil, session: session, usage: nil)
        ], to: calls)
        // Neither another `.record` file nor this name outside
        // `subagents/model-calls/` is a usage log.
        let decoy = [
            claudeSent(at, model: "claude-opus-4-5", session: session),
            claudeCame(at.addingTimeInterval(1), requestID: "req-decoy", session: session, usage: compactUsage)
        ]
        try write(decoy, to: calls.deletingLastPathComponent().appendingPathComponent("other.jsonl.record"))
        try write(decoy, to: home.appendingPathComponent(".claude/projects/-Users-example-project-b/\(session)/calls.jsonl.record"))

        let sink = CapturingSink()
        let snapshot = await CostUsageScanner.scan(tool: .claude, homeDirectory: home.path, now: now, eventSink: sink)
        let events = await sink.events()
        XCTAssertEqual(events.count, 1)
        let call = try XCTUnwrap(events.first)
        XCTAssertEqual(call.model, "claude-opus-4-5")
        XCTAssertEqual(call.sessionId, session)
        XCTAssertEqual(call.requestId, "req-compact-1")
        XCTAssertNil(call.messageId)
        XCTAssertEqual(call.isSidechain, true)
        XCTAssertEqual(call.pathRole, .subagent)
        XCTAssertEqual(call.input, 1_800)
        XCTAssertEqual(call.output, 7_700)
        XCTAssertEqual(call.cache, 290_400)
        XCTAssertEqual(call.cacheCreation, 400)
        XCTAssertEqual(call.cacheCreation1h, 300)
        XCTAssertEqual(call.serviceTier, "fast")
        XCTAssertEqual(call.durationMs, 70_000)
        XCTAssertEqual(call.projectPath, "/Users/example/project-b")

        // Priced exactly as the same response in a transcript would be.
        let reference = try makeHome("ModelCallsReference")
        defer { try? FileManager.default.removeItem(at: reference) }
        try write([
            #"{"type":"assistant","timestamp":"\#(stamp(at.addingTimeInterval(70)))","sessionId":"\#(session)","requestId":"req-ref","message":{"id":"msg-ref","model":"claude-opus-4-5","usage":\#(compactUsage)}}"#
        ], to: reference.appendingPathComponent(".claude/projects/-Users-example-project-b/\(session).jsonl"))
        let referenceSnapshot = await CostUsageScanner.scan(tool: .claude, homeDirectory: reference.path, now: now)
        let cost = try XCTUnwrap(snapshot?.allTimeCostUSD)
        XCTAssertGreaterThan(cost, 0)
        XCTAssertEqual(cost, try XCTUnwrap(referenceSnapshot?.allTimeCostUSD), accuracy: 1e-9)
        XCTAssertEqual(snapshot?.allTimeTokens, referenceSnapshot?.allTimeTokens)
    }

    /// The row is keyed by request id, so the file growing — and the
    /// unchanged file being seen again — never moves or repeats it.
    func testClaudeModelCallRowsAreStableAcrossIncrementalScans() async throws {
        let home = try makeHome("ModelCallsLedger")
        defer { try? FileManager.default.removeItem(at: home) }
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("ModelCallsLedger")
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = "session-main-2"
        let at = now.addingTimeInterval(-3_600)
        let calls = modelCallsFile(home, session: session)
        let first = [
            claudeSent(at, model: "claude-opus-4-5", session: session),
            claudeCame(at.addingTimeInterval(30), requestID: "req-compact-a", session: session, usage: compactUsage)
        ]
        try write(first, to: calls, modified: now.addingTimeInterval(-600))
        _ = await CostUsageScanner.scan(tool: .claude, homeDirectory: home.path, now: now, eventSink: ledger)
        let before = try rows(directory, "SELECT id, dedupe_key, session_id, is_sidechain, path_role FROM usage_events")
        XCTAssertEqual(before.count, 1)
        XCTAssertEqual(before.first?[1].hasPrefix("r:"), true)
        XCTAssertEqual(Array(before.first?[2...] ?? []), [session, "1", "subagent"])

        _ = await CostUsageScanner.scan(tool: .claude, homeDirectory: home.path, now: now, eventSink: ledger)
        try write(first + [
            claudeSent(at.addingTimeInterval(600), model: "claude-opus-4-5", session: session),
            claudeCame(at.addingTimeInterval(630), requestID: "req-compact-b", session: session, usage: compactUsage)
        ], to: calls, modified: now.addingTimeInterval(-60))
        _ = await CostUsageScanner.scan(tool: .claude, homeDirectory: home.path, now: now, eventSink: ledger)

        let after = try rows(directory, "SELECT id, dedupe_key FROM usage_events ORDER BY ts")
        XCTAssertEqual(after.count, 2)
        XCTAssertEqual(after.first, Array(before.first?.prefix(2) ?? []))
        XCTAssertEqual(try rows(directory, "SELECT size > 0 FROM ingested_files WHERE tool = 'claude'"), [["1"]])
    }

    /// A cache entry from before native identities existed is completed in
    /// place; a model call already carries its own (request id alone) and
    /// keeps it, so its row stays the one `r:` row.
    func testIdentityBackfillKeepsAModelCallsOwnIdentity() async throws {
        let home = try makeHome("ModelCallsBackfill")
        defer { try? FileManager.default.removeItem(at: home) }
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("ModelCallsBackfill")
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = "session-main-3"
        let at = now.addingTimeInterval(-3_600)
        let calls = modelCallsFile(home, session: session)
        try write([
            claudeSent(at, model: "claude-opus-4-5", session: session),
            claudeCame(at.addingTimeInterval(30), requestID: "req-compact-c", session: session, usage: compactUsage)
        ], to: calls, modified: now.addingTimeInterval(-600))
        _ = await CostUsageScanner.scan(tool: .claude, homeDirectory: home.path, now: now, eventSink: ledger)
        let before = try rows(directory, "SELECT id, dedupe_key FROM usage_events")
        XCTAssertEqual(before.count, 1)
        XCTAssertEqual(before.first?[1].hasPrefix("r:"), true)

        // Mark the entry as written before the identity projection, and make
        // the ledger take the file again.
        var cache = CostUsageScanCache.load(homeDirectory: home.path, tool: .claude)
        XCTAssertEqual(cache.entries.count, 1)
        let entry = try XCTUnwrap(cache.entries.values.first)
        cache.store(entry.events, for: calls.path, mtime: entry.mtime, size: entry.size, usageParserVersion: 1)
        cache.saveIfDirty(homeDirectory: home.path, tool: .claude)
        try execute(directory, "DELETE FROM ingested_files WHERE tool = 'claude'")

        let sink = CapturingSink()
        _ = await CostUsageScanner.scan(tool: .claude, homeDirectory: home.path, now: now, eventSink: sink)
        let replayed = await sink.events()
        XCTAssertEqual(replayed.map { $0.nativeIdentity?.kind }, [CostUsageScanner.claudeModelCallIdentityKind])
        _ = await CostUsageScanner.scan(tool: .claude, homeDirectory: home.path, now: now, eventSink: ledger)
        XCTAssertEqual(try rows(directory, "SELECT id, dedupe_key FROM usage_events"), before)
    }

    func testOnlyTheModelCallsFileNameIsRecognized() {
        func url(_ path: String) -> URL { URL(fileURLWithPath: "/Users/example/.claude/projects/p/s/" + path) }
        XCTAssertTrue(CostUsageScanner.isClaudeModelCallsRecord(url("subagents/model-calls/calls.jsonl.record")))
        XCTAssertFalse(CostUsageScanner.isClaudeModelCallsRecord(url("subagents/model-calls/other.jsonl.record")))
        XCTAssertFalse(CostUsageScanner.isClaudeModelCallsRecord(url("subagents/calls.jsonl.record")))
        XCTAssertFalse(CostUsageScanner.isClaudeModelCallsRecord(url("model-calls/calls.jsonl.record")))
    }

    // MARK: - History

    func testCodexRolloutsAreReingestedOnceForTheGuardianFix() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("GuardianReingest")
        defer { try? FileManager.default.removeItem(at: directory) }
        try await ledger.ingest(UsageLedgerFixtures.batch(size: 100, events: [
            UsageLedgerFixtures.priced(UsageLedgerFixtures.event(date: now.addingTimeInterval(-3_600)))
        ]))
        try execute(directory, "DELETE FROM ledger_meta WHERE key = '\(UsageEventLedger.codexGuardianCopyKey)'")
        let reopened = try UsageEventLedger(url: directory.appendingPathComponent("usage_events.sqlite3"))
        try await reopened.runReingestMigrationsIfNeeded()
        XCTAssertEqual(try rows(directory, "SELECT COUNT(*) FROM ingested_files WHERE tool = 'codex'"), [["0"]])
        XCTAssertEqual(try rows(directory, "SELECT COUNT(*) FROM usage_events WHERE tool = 'codex'"), [["1"]])
        XCTAssertEqual(CostUsageScanner.codexParserVersion, 5)
    }

    private func execute(_ directory: URL, _ sql: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("usage_events.sqlite3").path, &db), SQLITE_OK)
        let handle = try XCTUnwrap(db)
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 5_000)
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
    }
}
