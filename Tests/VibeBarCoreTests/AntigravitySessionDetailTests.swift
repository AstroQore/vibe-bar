import SQLite3
import XCTest
@testable import VibeBarCore

/// The Sessions page's masthead facts for an AntiGravity conversation:
/// what the conversation database says (`AntigravitySessionFactsReader`),
/// what the usage ledger says (`UsageEventLedger.sessionModelUsage`), and
/// the join (`SessionDetailStatsService`). Every database is built here, in
/// a temporary directory, from synthetic protobuf; every id is made up.
final class AntigravitySessionDetailTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_780_000_000)
    private let sessionID = "00000000-0000-4000-8000-000000000001"

    // MARK: - Protobuf

    private func varint(_ value: UInt64) -> [UInt8] {
        var value = value
        var out: [UInt8] = []
        repeat {
            var byte = UInt8(value & 0x7F)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            out.append(byte)
        } while value != 0
        return out
    }

    private func bytesField(_ number: Int, _ payload: [UInt8]) -> [UInt8] {
        varint(UInt64(number << 3 | 2)) + varint(UInt64(payload.count)) + payload
    }

    private func varintField(_ number: Int, _ value: UInt64) -> [UInt8] {
        varint(UInt64(number << 3)) + varint(value)
    }

    private func metadata(at date: Date) -> Data {
        let seconds = UInt64(date.timeIntervalSince1970)
        return Data(bytesField(1, varintField(1, seconds) + varintField(2, 500_000_000)) + varintField(3, 1))
    }

    private func response(calls: [String]) -> Data {
        var body = bytesField(6, Array("synthetic-response-id".utf8))
        for (index, name) in calls.enumerated() {
            body += bytesField(7, bytesField(1, Array("call-\(index)".utf8)) + bytesField(2, Array(name.utf8)) + bytesField(3, Array("{}".utf8)))
        }
        return Data(bytesField(1, [0x08, 0x01]) + bytesField(20, body))
    }

    // MARK: - Database

    private struct Step {
        var type: Int
        var offset: TimeInterval
        var payload: Data? = nil
        var error: Bool = false
        var hasMetadata = true
    }

    private func makeDatabase(_ steps: [Step]) throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarAntigravityDetail-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(sessionID).db")
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        let schema = """
            CREATE TABLE steps (idx integer, step_type integer NOT NULL DEFAULT 0, status integer NOT NULL DEFAULT 0,
                has_subtrajectory numeric NOT NULL DEFAULT false, metadata blob, error_details blob, permissions blob,
                task_details blob, render_info blob, step_payload blob, step_format integer NOT NULL DEFAULT 0, PRIMARY KEY (idx));
            CREATE TABLE gen_metadata (idx integer, data blob, size integer NOT NULL DEFAULT 0, PRIMARY KEY (idx));
            """
        XCTAssertEqual(sqlite3_exec(database, schema, nil, nil, nil), SQLITE_OK)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, step) in steps.enumerated() {
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(
                database,
                "INSERT INTO steps (idx, step_type, status, metadata, error_details, step_payload) VALUES (?, ?, ?, ?, ?, ?)",
                -1, &statement, nil
            ), SQLITE_OK)
            sqlite3_bind_int64(statement, 1, Int64(index))
            sqlite3_bind_int64(statement, 2, Int64(step.type))
            sqlite3_bind_int64(statement, 3, step.error ? 7 : 3)
            func bind(_ data: Data?, _ column: Int32) {
                guard let data else { sqlite3_bind_null(statement, column); return }
                _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, column, $0.baseAddress, Int32(data.count), transient) }
            }
            bind(step.hasMetadata ? metadata(at: t0.addingTimeInterval(step.offset)) : nil, 4)
            bind(step.error ? Data([0x0A, 0x02, 0x6E, 0x6F]) : nil, 5)
            bind(step.payload ?? Data([0x0A, 0x00]), 6)
            XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
            sqlite3_finalize(statement)
        }
        return (url, directory.deletingLastPathComponent())
    }

    // MARK: - Reader

    func testReaderCountsPromptsCallsFailuresAndStepTimes() throws {
        let (url, root) = try makeDatabase([
            Step(type: 14, offset: 0),
            Step(type: 15, offset: 3, payload: response(calls: ["run_command", "view_file"])),
            Step(type: 21, offset: 5, error: true),
            Step(type: 8, offset: 6),
            Step(type: 15, offset: 9, payload: response(calls: ["run_command"])),
            Step(type: 21, offset: 11),
            Step(type: 23, offset: 12),
            Step(type: 14, offset: 40),
            Step(type: 15, offset: 87, payload: response(calls: [])),
        ])
        defer { try? FileManager.default.removeItem(at: root) }

        let facts = try XCTUnwrap(AntigravitySessionFactsReader.read(at: url))
        XCTAssertEqual(facts.promptCount, 2)
        XCTAssertEqual(facts.toolCallCount, 3)
        XCTAssertEqual(facts.commandCount, 2)
        XCTAssertEqual(facts.failedToolCount, 1)
        XCTAssertEqual(try XCTUnwrap(facts.firstStepAt).timeIntervalSince1970, t0.timeIntervalSince1970 + 0.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(facts.lastStepAt).timeIntervalSince1970, t0.timeIntervalSince1970 + 87.5, accuracy: 0.001)
        XCTAssertTrue(facts.requestUsage.isZero, "no gen_metadata rows")
    }

    func testReaderFallsBackToActionStepsWhenResponsesNameNoCalls() throws {
        let (url, root) = try makeDatabase([
            Step(type: 14, offset: 0, hasMetadata: false),
            Step(type: 15, offset: 1, payload: Data([0x0A, 0x00])),
            Step(type: 132, offset: 2),
            Step(type: 101, offset: 3),
            Step(type: 98, offset: 4),
        ])
        defer { try? FileManager.default.removeItem(at: root) }

        let facts = try XCTUnwrap(AntigravitySessionFactsReader.read(at: url))
        XCTAssertEqual(facts.toolCallCount, 2)
        XCTAssertEqual(facts.commandCount, 0)
        // The first step had no metadata; the next one's time stands in.
        XCTAssertEqual(try XCTUnwrap(facts.firstStepAt).timeIntervalSince1970, t0.timeIntervalSince1970 + 1.5, accuracy: 0.001)
    }

    func testReaderRefusesWhatIsNotAConversationDatabase() throws {
        XCTAssertNil(AntigravitySessionFactsReader.read(at: URL(fileURLWithPath: "/Users/example/missing.db")))
        XCTAssertNil(AntigravitySessionFactsReader.read(at: URL(fileURLWithPath: "/Users/example/conversation.pb")))
    }

    func testToolCallNamesAndTimestampsReadOnlyTheirOwnFields() {
        XCTAssertEqual(AntigravitySessionFactsReader.toolCallNames(inResponsePayload: response(calls: ["grep_search", "list_dir"])), ["grep_search", "list_dir"])
        XCTAssertEqual(AntigravitySessionFactsReader.toolCallNames(inResponsePayload: Data([0xFF, 0xFF])), [])
        // A varint that is not a plausible time is not one.
        XCTAssertNil(AntigravitySessionFactsReader.creationDate(inStepMetadata: Data(bytesField(1, varintField(1, 42)))))
    }

    // MARK: - Ledger

    func testLedgerSessionModelUsageIsPerModelForOneSession() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("AntigravitySessionUsage")
        defer { try? FileManager.default.removeItem(at: directory) }
        func event(_ offset: TimeInterval, model: String, session: String, message: String) -> CostUsageScanCache.ParsedEvent {
            UsageLedgerFixtures.event(
                date: t0.addingTimeInterval(offset), model: model, input: 100, output: 20, cache: 300,
                sessionId: session, messageId: message, harness: .antigravity
            )
        }
        try await ledger.ingest(UsageLedgerFixtures.batch(
            tool: .antigravity,
            path: "/Users/example/.gemini/antigravity/conversations/\(sessionID).db",
            events: [
                UsageLedgerFixtures.priced(event(0, model: "Gemini Example", session: sessionID, message: "m1"), costUSD: 0.5),
                UsageLedgerFixtures.priced(event(60, model: "Gemini Example", session: sessionID, message: "m2"), costUSD: 0.25),
                UsageLedgerFixtures.priced(event(90, model: "Unknown Example", session: sessionID, message: "m3"), costUSD: nil),
            ]
        ))
        try await ledger.ingest(UsageLedgerFixtures.batch(
            tool: .antigravity,
            path: "/Users/example/.gemini/antigravity/conversations/other.db",
            events: [UsageLedgerFixtures.priced(event(10, model: "Gemini Example", session: "other", message: "m4"))]
        ))

        let rows = try await ledger.sessionModelUsage(tool: .antigravity, sessionID: sessionID)
        XCTAssertEqual(rows.map(\.model), ["Gemini Example", "Unknown Example"])
        XCTAssertEqual(rows[0].requests, 2)
        XCTAssertEqual(rows[0].costMicros, 750_000)
        XCTAssertEqual(rows[0].unpriced, 0)
        XCTAssertEqual(rows[0].tokens.input + rows[0].tokens.output, 240)
        XCTAssertEqual(rows[0].lastAt.timeIntervalSince1970, t0.timeIntervalSince1970 + 60, accuracy: 1)
        XCTAssertEqual(rows[1].unpriced, 1)
        let none = try await ledger.sessionModelUsage(tool: .claude, sessionID: sessionID)
        XCTAssertTrue(none.isEmpty)
    }

    // MARK: - Join

    private func summary(model: String? = nil, projectDir: String? = nil, sourcePath: String? = nil) -> SessionSummary {
        SessionSummary(
            provider: .antigravity,
            sessionID: sessionID,
            providerVariant: "ide",
            model: model,
            projectDir: projectDir,
            createdAt: t0.addingTimeInterval(10),
            lastActiveAt: t0.addingTimeInterval(14),
            sourcePath: sourcePath ?? "/Users/example/.gemini/antigravity/conversations/\(sessionID).db"
        )
    }

    func testJoinPrefersTheLedgerAndTheStepTimes() throws {
        let facts = AntigravitySessionFacts(
            promptCount: 1, toolCallCount: 3, commandCount: 1, failedToolCount: 0,
            firstStepAt: t0, lastStepAt: t0.addingTimeInterval(87),
            requestUsage: SessionStructure.TokenUsage(input: 1, output: 1), requestModels: ["MODEL_PLACEHOLDER_EXAMPLE"]
        )
        let ledger = [
            UsageLedgerSessionModelUsage(
                model: "Gemini Example", requests: 2, firstAt: t0.addingTimeInterval(10), lastAt: t0.addingTimeInterval(14),
                tokens: UsageTokenSplit(input: 100, output: 50, cacheRead: 900, cacheWrite: 0), costMicros: 120_000, unpriced: 0
            ),
            UsageLedgerSessionModelUsage(
                model: "Unknown Example", requests: 1, firstAt: t0.addingTimeInterval(12), lastAt: t0.addingTimeInterval(12),
                tokens: UsageTokenSplit(input: 10, output: 5), costMicros: 0, unpriced: 1
            ),
        ]
        let stats = try XCTUnwrap(SessionDetailStatsService.antigravityStats(summary: summary(), facts: facts, ledger: ledger))
        XCTAssertEqual(stats.promptCount, 1)
        XCTAssertEqual(stats.toolCallCount, 3)
        XCTAssertEqual(stats.models, ["Gemini Example", "Unknown Example"])
        XCTAssertEqual(stats.totalTokens, 1_065)
        XCTAssertEqual(stats.totalUsage.cacheRead, 900)
        XCTAssertEqual(stats.usageSource, .usageLedger)
        XCTAssertEqual(try XCTUnwrap(stats.estimatedCostUSD), 0.12, accuracy: 0.000_001)
        XCTAssertTrue(stats.hasUnpricedUsage)
        XCTAssertEqual(stats.startedAt, t0)
        XCTAssertEqual(stats.endedAt, t0.addingTimeInterval(87))
        XCTAssertEqual(stats.durationMs, 87_000)
        XCTAssertEqual(stats.kind, .interactive)
    }

    func testJoinFallsBackToTheDatabaseUnpricedAndResolvesModelLabels() throws {
        let facts = AntigravitySessionFacts(
            promptCount: 2,
            requestUsage: SessionStructure.TokenUsage(input: 40, cacheRead: 60, output: 10),
            requestModels: ["MODEL_PLACEHOLDER_EXAMPLE"]
        )
        let stats = try XCTUnwrap(SessionDetailStatsService.antigravityStats(
            summary: summary(projectDir: "/Users/example/Code/alpha"), facts: facts, ledger: [],
            resolveModel: { $0 == "MODEL_PLACEHOLDER_EXAMPLE" ? "Gemini Example" : $0 }
        ))
        XCTAssertEqual(stats.totalTokens, 110)
        XCTAssertEqual(stats.usageSource, .summedMessages)
        XCTAssertNil(stats.estimatedCostUSD)
        XCTAssertEqual(stats.models, ["Gemini Example"])
        XCTAssertEqual(stats.cwd, "/Users/example/Code/alpha")
        // No step times: the row's own dates.
        XCTAssertEqual(stats.startedAt, t0.addingTimeInterval(10))
        XCTAssertEqual(stats.durationMs, 4_000)
    }

    func testJoinWithNothingKnownIsNil() {
        XCTAssertNil(SessionDetailStatsService.antigravityStats(summary: summary(model: "x"), facts: nil, ledger: []))
    }

    func testServiceReadsOnceUntilTheFileOrTheLedgerMoves() async throws {
        let (url, root) = try makeDatabase([Step(type: 14, offset: 0)])
        defer { try? FileManager.default.removeItem(at: root) }
        let reads = Counter()
        let revision = Counter()
        let service = SessionDetailStatsService(
            ledgerUsage: { _, _ in [] },
            ledgerRevision: { UInt64(revision.value) },
            readFacts: { url in
                reads.increment()
                return AntigravitySessionFactsReader.read(at: url)
            }
        )
        let row = summary(sourcePath: url.path)
        let first = await service.stats(for: row)
        XCTAssertEqual(first?.promptCount, 1)
        _ = await service.stats(for: row)
        XCTAssertEqual(reads.value, 1)
        revision.increment()
        _ = await service.stats(for: row)
        XCTAssertEqual(reads.value, 2)

        let codex = SessionSummary(provider: .codex, sessionID: "c", sourcePath: "/Users/example/c.jsonl")
        let unsupported = await service.stats(for: codex)
        XCTAssertNil(unsupported)
    }

    // MARK: - Review fixes

    func testModelChipsShowTheCanonicalIDAndKeepTheRawLabel() throws {
        let ledger = [
            UsageLedgerSessionModelUsage(
                model: "Gemini 3.5 Flash (High)", requests: 1, firstAt: t0, lastAt: t0,
                tokens: UsageTokenSplit(input: 10, output: 5), costMicros: 1_000, unpriced: 0
            ),
        ]
        let stats = try XCTUnwrap(SessionDetailStatsService.antigravityStats(summary: summary(), facts: AntigravitySessionFacts(), ledger: ledger))
        XCTAssertEqual(stats.models, ["Gemini 3.5 Flash (High)"], "stats keep the provider's label")

        let chips = SessionModelChips.entries(["Gemini 3.5 Flash (High)", "gemini-3.5-flash-high", "claude-sonnet-4-5", "MODEL_PLACEHOLDER_M1"])
        XCTAssertEqual(chips.map(\.display), ["gemini-3.5-flash-high", "claude-sonnet-4-5", "Unlabelled model"])
        XCTAssertEqual(chips.map(\.raw), ["Gemini 3.5 Flash (High)", "claude-sonnet-4-5", "MODEL_PLACEHOLDER_M1"])
    }

    func testAnUnreadableDatabaseIsRetriedNotRemembered() async throws {
        let reads = Counter()
        let readable = Counter()
        let facts = AntigravitySessionFacts(promptCount: 2, toolCallCount: 1)
        let row = UsageLedgerSessionModelUsage(
            model: "gemini-example", requests: 1, firstAt: t0, lastAt: t0,
            tokens: UsageTokenSplit(input: 10), costMicros: 0, unpriced: 1
        )
        let service = SessionDetailStatsService(
            ledgerUsage: { _, _ in [row] },
            ledgerRevision: { 0 },
            readFacts: { _ in
                reads.increment()
                return readable.value > 0 ? facts : nil
            }
        )
        let db = summary(sourcePath: "/Users/example/.gemini/antigravity/conversations/\(sessionID).db")
        let missed = await service.stats(for: db)
        XCTAssertEqual(missed?.hasStepCounts, false)
        readable.increment()
        let retried = await service.stats(for: db)
        XCTAssertEqual(reads.value, 2, "the miss was not cached")
        XCTAssertEqual(retried?.promptCount, 2)
        XCTAssertEqual(retried?.hasStepCounts, true)
        _ = await service.stats(for: db)
        XCTAssertEqual(reads.value, 2, "a successful read is cached")

        // A `.pb` snapshot has nothing to read; its answer is kept.
        let pb = summary(sourcePath: "/Users/example/.gemini/antigravity/conversations/\(sessionID).pb")
        let pbReads = Counter()
        let pbService = SessionDetailStatsService(
            ledgerUsage: { _, _ in [row] },
            ledgerRevision: { 0 },
            readFacts: { _ in pbReads.increment(); return nil }
        )
        _ = await pbService.stats(for: pb)
        _ = await pbService.stats(for: pb)
        XCTAssertEqual(pbReads.value, 1)
    }

    func testUnknownCountsAreAbsentNotZero() throws {
        let ledger = [
            UsageLedgerSessionModelUsage(
                model: "gemini-example", requests: 1, firstAt: t0, lastAt: t0,
                tokens: UsageTokenSplit(input: 100, output: 20), costMicros: 5_000, unpriced: 0
            ),
        ]
        let unknown = try XCTUnwrap(SessionDetailStatsService.antigravityStats(summary: summary(), facts: nil, ledger: ledger))
        XCTAssertFalse(unknown.hasStepCounts)
        XCTAssertEqual(unknown.stepCountsUnavailable, true)
        XCTAssertEqual(unknown.totalTokens, 120, "the usage still shows")

        let known = try XCTUnwrap(SessionDetailStatsService.antigravityStats(summary: summary(), facts: AntigravitySessionFacts(), ledger: ledger))
        XCTAssertTrue(known.hasStepCounts, "a measured zero is a zero")

        // A stats row written before the field existed decodes as known.
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(SessionStats(promptCount: 4))) as! [String: Any]
        legacy.removeValue(forKey: "stepCountsUnavailable")
        let decoded = try JSONDecoder().decode(SessionStats.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertTrue(decoded.hasStepCounts)
        XCTAssertEqual(decoded.promptCount, 4)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }
}
