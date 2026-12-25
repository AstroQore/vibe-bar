import XCTest
import SQLite3
@testable import VibeBarCore

/// AntiGravity IDE sessions ship as one SQLite database per
/// conversation under `~/.gemini/antigravity/conversations/<UUID>.db`.
/// The `gen_metadata.data` BLOB is a protobuf message whose schema
/// was reverse-engineered with `protoc --decode_raw`; this suite
/// exercises both the raw decoder (`AntigravitySessionReader`) and
/// the end-to-end scanner against synthetic databases.
final class AntigravityCostScannerTests: XCTestCase {
    // MARK: - Protobuf encoder helpers (test-only, mirrors xAI / Google wire format)

    private func encodeVarint(_ value: UInt64) -> [UInt8] {
        var bytes: [UInt8] = []
        var v = value
        while v > 0x7F {
            bytes.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        bytes.append(UInt8(v & 0x7F))
        return bytes
    }

    private func encodeTag(field: UInt64, wire: UInt64) -> [UInt8] {
        encodeVarint((field << 3) | wire)
    }

    private func encodeVarintField(_ field: UInt64, _ value: UInt64) -> [UInt8] {
        encodeTag(field: field, wire: 0) + encodeVarint(value)
    }

    private func encodeLengthDelimited(_ field: UInt64, _ payload: [UInt8]) -> [UInt8] {
        encodeTag(field: field, wire: 2) + encodeVarint(UInt64(payload.count)) + payload
    }

    private func encodeString(_ field: UInt64, _ value: String) -> [UInt8] {
        encodeLengthDelimited(field, [UInt8](value.utf8))
    }

    /// Build a `gen_metadata.data` blob matching AntiGravity's schema:
    ///   `1` (outer message)
    ///     `4` (usage): per-turn token counts
    ///     `9` (system): wall-clock timestamp under `4`
    private func encodeTurnBlob(
        seconds: UInt64,
        nanos: UInt64 = 0,
        systemPrompt: UInt64 = 1132,
        input: UInt64,
        output: UInt64,
        cumulativeCache: UInt64,
        thoughts: UInt64 = 0,
        tool: UInt64 = 0,
        requestId: String = "test-request",
        model: String? = "gemini-3-flash-a",
        modelEnum: String? = nil,
        modelLabel: String? = nil
    ) -> Data {
        var usage: [UInt8] = []
        usage += encodeVarintField(1, systemPrompt)
        usage += encodeVarintField(2, input)
        usage += encodeVarintField(3, output)
        if cumulativeCache > 0 { usage += encodeVarintField(5, cumulativeCache) }
        usage += encodeVarintField(6, 24)
        if thoughts > 0 { usage += encodeVarintField(9, thoughts) }
        if tool > 0 { usage += encodeVarintField(10, tool) }
        usage += encodeString(11, requestId)

        let timeBlock = encodeVarintField(1, seconds) + encodeVarintField(2, nanos)
        let systemBlock = encodeLengthDelimited(4, timeBlock)

        var outer = encodeLengthDelimited(4, usage) + encodeLengthDelimited(9, systemBlock)
        if let model {
            outer += encodeString(19, model)
        }
        if let modelEnum {
            let precedingMetadata =
                encodeString(1, "last_step_index") + encodeString(2, "1")
            outer += encodeLengthDelimited(20, precedingMetadata)
            let modelMetadata =
                encodeString(1, "model_enum") + encodeString(2, modelEnum)
            outer += encodeLengthDelimited(20, modelMetadata)
        }
        if let modelLabel {
            outer += encodeString(21, modelLabel)
        }
        let blob = encodeLengthDelimited(1, outer)
        return Data(blob)
    }

    // MARK: - SQLite synthesis

    private struct TurnSpec {
        let idx: Int
        let blob: Data
    }

    /// Create a minimal AntiGravity-shaped database with just the
    /// columns the scanner reads.
    private func writeAntigravityDB(at url: URL, turns: [TurnSpec]) throws {
        var db: OpaquePointer?
        XCTAssertEqual(
            sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil),
            SQLITE_OK
        )
        defer { sqlite3_close_v2(db) }
        let create = "CREATE TABLE gen_metadata(idx integer PRIMARY KEY, data blob, size integer NOT NULL DEFAULT 0)"
        XCTAssertEqual(sqlite3_exec(db, create, nil, nil, nil), SQLITE_OK)

        for spec in turns {
            var statement: OpaquePointer?
            let insert = "INSERT INTO gen_metadata(idx, data, size) VALUES (?, ?, ?)"
            XCTAssertEqual(sqlite3_prepare_v2(db, insert, -1, &statement, nil), SQLITE_OK)
            sqlite3_bind_int(statement, 1, Int32(spec.idx))
            spec.blob.withUnsafeBytes { raw in
                sqlite3_bind_blob(statement, 2,
                                  raw.baseAddress, Int32(spec.blob.count),
                                  unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            sqlite3_bind_int64(statement, 3, sqlite3_int64(spec.blob.count))
            XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
            sqlite3_finalize(statement)
        }
    }

    func testColdScanAfterFolding() async throws {
        try await checkFoldedScan(legacy: false)
    }

    func testUpgradeUnchangedDatabaseWithLegacyRollups() async throws {
        try await checkFoldedScan(legacy: true)
    }

    func testReturningLegacySourceAfterOtherDatabaseWasScanned() async throws {
        try await checkFoldedScan(legacy: true, temporarilyUnavailable: true)
    }

    func testFoldedV3CountersStillPreventColdIngest() async throws {
        try await checkFoldedScan(legacy: true, doubled: true)
    }

    private func checkFoldedScan(legacy: Bool, temporarilyUnavailable: Bool = false, doubled: Bool = false) async throws {
        let folder = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent(".gemini/antigravity/conversations")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("conversation.db")
        let base: UInt64 = 1_796_100_000
        let expected = base + 40 * 86_400
        let relativeClock = encodeLengthDelimited(10, encodeVarintField(1, 2_000))
        let usage = encodeVarintField(2, 11)
            + encodeVarintField(3, 7)
            + encodeString(7, "model-message")
            + encodeString(11, "response")
        let outer = encodeLengthDelimited(4, usage) + encodeLengthDelimited(9, relativeClock)
        let first = Data(encodeLengthDelimited(1, outer) + encodeString(4, "model-step"))
        try writeAntigravityDB(at: url, turns: [TurnSpec(idx: 1, blob: first)])
        do {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let schema = """
                CREATE TABLE steps(metadata BLOB);
                CREATE TABLE trajectory_metadata_blob(id INTEGER PRIMARY KEY, data BLOB);
                """
            XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
            let metadata = encodeLengthDelimited(1, encodeVarintField(1, expected))
                + encodeString(12, "model-step")
                + encodeLengthDelimited(9, encodeString(7, "model-message"))
            let unrelated = encodeLengthDelimited(1, encodeVarintField(1, base))
                + encodeString(12, "model-step")
                + encodeLengthDelimited(9, encodeString(7, "different-message"))
            let start = encodeLengthDelimited(2, encodeVarintField(1, base))
            let rows = [
                ("INSERT INTO steps VALUES (?)", metadata),
                ("INSERT INTO steps VALUES (?)", unrelated),
                ("INSERT INTO trajectory_metadata_blob VALUES (1, ?)", start)
            ]
            for (query, bytes) in rows {
                var statement: OpaquePointer?
                XCTAssertEqual(sqlite3_prepare_v2(db, query, -1, &statement, nil), SQLITE_OK)
                defer { sqlite3_finalize(statement) }
                bytes.withUnsafeBytes {
                    _ = sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32($0.count),
                                          unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
                XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
            }
        }


        let ledger = try UsageEventLedger(url: folder.appendingPathComponent("usage_events.sqlite3"))
        let now = Date(timeIntervalSince1970: Double(expected))
        let old = UsageLedgerFixtures.event(date: Date(timeIntervalSince1970: Double(base + 2)),
            model: "antigravity-default", input: 11, output: doubled ? 14 : 7, sessionId: "conversation",
            messageId: "response", harness: .antigravity)
        let discovered = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil
        ).first { $0.lastPathComponent == url.lastPathComponent })
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: discovered.path)
        let values = try discovered.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        try await ledger.ingest(UsageLedgerFixtures.batch(tool: .antigravity, path: legacy ? discovered.path : url.path,
            mtime: try XCTUnwrap(values.contentModificationDate), size: Int64(try XCTUnwrap(values.fileSize)),
            events: [UsageLedgerFixtures.priced(old)]))
        try await ledger.rollupAndPrune(now: now, detailDays: 30, retentionDays: 90)
        if legacy {
            // Simulate a pre-upgrade ledger with only the old source fingerprint.
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(folder.appendingPathComponent("usage_events.sqlite3").path, &db), SQLITE_OK)
            // The ledger holds its own connection to this file and may be mid-write:
            // wait for it as the ledger itself does, rather than fail with SQLITE_BUSY.
            sqlite3_busy_timeout(db, 5_000)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db, """
                DELETE FROM antigravity_folded;
                DELETE FROM ledger_meta WHERE key IN ('antigravity_model_step_clock_v1', 'antigravity_fields_v1', 'antigravity_reclock_v1');
                """, nil, nil, nil), SQLITE_OK)
        }
        let reopened = try UsageEventLedger(url: folder.appendingPathComponent("usage_events.sqlite3"))
        if temporarilyUnavailable {
            let backup = folder.appendingPathComponent("away.db")
            try FileManager.default.moveItem(at: discovered, to: backup)
            let healthy = root.appendingPathComponent("healthy.db")
            try writeAntigravityDB(at: healthy, turns: [TurnSpec(idx: 1, blob: encodeTurnBlob(
                seconds: expected, input: 3, output: 2, cumulativeCache: 0, requestId: "fresh"))])
            for corrupt in [false, true] {
                if corrupt { try Data("unreadable".utf8).write(to: discovered) }
                let partial = await CostUsageScanner.scan(tool: .antigravity, homeDirectory: folder.path,
                                                        now: now, eventSink: reopened)
                XCTAssertEqual(partial?.todayTokens, 5)
                let pending = try await reopened.legacyAntigravityFiles()
                XCTAssertNotNil(pending[CostUsageScanCache.entryKey(for: discovered.path)])
            }
            try FileManager.default.removeItem(at: discovered)
            try FileManager.default.moveItem(at: backup, to: discovered)
            try FileManager.default.removeItem(at: healthy)
        }
        let extra = temporarilyUnavailable ? 1 : 0
        let filter = UsageLedgerFixtures.wideFilter(around: now)
        let before = try await reopened.summary(filter)
        XCTAssertEqual(before.requests, 1 + extra)
        for _ in 1...2 {
            CostUsageScanCache.eraseAll(homeDirectory: folder.path)
            let snap = await CostUsageScanner.scan(tool: .antigravity, homeDirectory: folder.path,
                                                    now: now, eventSink: reopened)
            XCTAssertEqual(snap?.allTimeTokens, 18)
            XCTAssertEqual(snap?.todayTokens, 0)
            let after = try await reopened.summary(filter)
            XCTAssertEqual(after.requests, 1 + extra, "A single request must stay single after re-ingest")
        }
        // A new request in this same old conversation shares its
        // legacy day, but has a later step and its own response ID.
        do {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(discovered.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let nextUsage = encodeVarintField(2, 11) + encodeVarintField(3, 7)
                + encodeString(7, "next-message") + encodeString(11, "next-response")
            let nextOuter = encodeLengthDelimited(4, nextUsage) + encodeLengthDelimited(9, relativeClock)
            let next = encodeLengthDelimited(1, nextOuter) + encodeString(4, "next-step")
            let metadata = encodeLengthDelimited(1, encodeVarintField(1, expected + 60))
                + encodeString(12, "next-step")
                + encodeLengthDelimited(9, encodeString(7, "next-message"))
            for (sql, bytes) in [("INSERT INTO gen_metadata(idx,data) VALUES (2,?)", next),
                                 ("INSERT INTO steps VALUES (?)", metadata)] {
                var stmt: OpaquePointer?
                XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
                defer { sqlite3_finalize(stmt) }
                bytes.withUnsafeBytes {
                    _ = sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32($0.count),
                                          unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
                XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
            }
        }
        for _ in 1...2 {
            CostUsageScanCache.eraseAll(homeDirectory: folder.path)
            let snap = await CostUsageScanner.scan(tool: .antigravity, homeDirectory: folder.path,
                                                    now: now.addingTimeInterval(120), eventSink: reopened)
            XCTAssertEqual(snap?.todayTokens, 18)
            XCTAssertEqual(snap?.allTimeTokens, 36)
            let after = try await reopened.summary(filter)
            XCTAssertEqual(after.requests, 2 + extra)
        }
        let other = try await reopened.antigravityFolds(sessionID: "another")
        XCTAssertTrue(other.dates.isEmpty)
        let receipts = try await reopened.antigravityFolds(sessionID: "conversation")
        XCTAssertNil(receipts.dates[AntigravityFoldHistory.key(receipts.source, "brand-new")])
        if !legacy {
            XCTAssertEqual(receipts.dates.count, 1)
            try await reopened.rollupAndPrune(now: now, detailDays: 30, retentionDays: 35)
            let expired = try await reopened.antigravityFolds(sessionID: "conversation")
            XCTAssertTrue(expired.dates.isEmpty)
        }
    }

    func testLegacyBudgetCannotHideAnotherTurnAfterAnUnchangedScan() throws {
        let original = Date(timeIntervalSince1970: 1_796_100_000)
        let step = original.addingTimeInterval(40 * 86_400)
        let first = try XCTUnwrap(AntigravitySessionReader.decodeTurn(blob: encodeTurnBlob(
            seconds: 1_796_100_000, input: 11, output: 7, cumulativeCache: 0, requestId: "first"
        )))
        let second = try XCTUnwrap(AntigravitySessionReader.decodeTurn(blob: encodeTurnBlob(
            seconds: 1_796_100_000, input: 11, output: 7, cumulativeCache: 0, requestId: "second"
        )))
        var folds = AntigravityFoldHistory(source: "conversation")
        folds.legacyDays[Calendar.current.startOfDay(for: original)] =
            .init(requests: 1, input: 11, output: 7, cache: 0)
        let matches = folds.recover([
            .init(file: "b", session: "later", turn: second, step: step),
            .init(file: "a", session: "first", turn: first, step: original)
        ])
        let source = PrivacyPreservingHash.fileComponent(prefix: "ag-session", rawValue: "first")
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches.first?.hash, AntigravityFoldHistory.key(source, "first"))
    }

    func testMultipleLegacyTurnsShareTheOldDoubledOutput() throws {
        let date = Date(timeIntervalSince1970: 1_796_100_000)
        let candidates = try ["one", "two"].map { id in
            let turn = try XCTUnwrap(AntigravitySessionReader.decodeTurn(blob: encodeTurnBlob(
                seconds: 1_796_100_000, input: 12, output: 3, cumulativeCache: 0, requestId: id
            )))
            return AntigravityFoldHistory.Candidate(file: "db", session: "c", turn: turn, step: date)
        }
        var history = AntigravityFoldHistory(source: "c")
        history.legacyDays[Calendar.current.startOfDay(for: date)] = .init(requests: 2, input: 24, output: 12, cache: 0)
        XCTAssertEqual(history.recover(candidates).count, 2)
    }

    func testLaterBatchReleasesEarlierProvisionalClaim() async throws {
        let (ledger, home) = try UsageLedgerFixtures.makeLedger("LegacyOrder")
        defer { cleanup(home) }
        let original = Date(timeIntervalSince1970: 1_796_100_000)
        let first = try XCTUnwrap(AntigravitySessionReader.decodeTurn(blob: encodeTurnBlob(
            seconds: 1_796_100_000, input: 11, output: 7, cumulativeCache: 0, requestId: "response"
        )))
        let day = await ledger.dayString(for: original)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appendingPathComponent("usage_events.sqlite3").path, &db), SQLITE_OK)
        // The ledger holds its own connection to this file and may be mid-write:
        // wait for it as the ledger itself does, rather than fail with SQLITE_BUSY.
        sqlite3_busy_timeout(db, 5_000)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            INSERT INTO antigravity_legacy_files VALUES ('a',1,1,'\(day)'),('b',1,1,'\(day)');
            INSERT INTO antigravity_legacy_days(day, requests,input,output,cache_read) VALUES ('\(day)',1,11,7,0);
            """, nil, nil, nil), SQLITE_OK)
        try await ledger.recoverAntigravityFolds([
            .init(file: "b", session: "later", turn: first, step: original.addingTimeInterval(40 * 86_400))
        ], completed: ["b"])
        let b = try await ledger.antigravityFolds(sessionID: "later")
        XCTAssertEqual(b.dates.count, 1)
        try await ledger.recoverAntigravityFolds([
            .init(file: "a", session: "earlier", turn: first, step: original)
        ], completed: ["a"])
        let released = try await ledger.antigravityFolds(sessionID: "later")
        let winner = try await ledger.antigravityFolds(sessionID: "earlier")
        let replay = try await ledger.antigravityReplayFiles()
        XCTAssertTrue(released.dates.isEmpty)
        XCTAssertEqual(winner.dates.count, 1)
        XCTAssertEqual(replay, ["b"])
        let later = original.addingTimeInterval(40 * 86_400)
        try await ledger.rollupAndPrune(now: later, detailDays: 30, retentionDays: 35)
        let pending = try await ledger.antigravityReplayFiles()
        XCTAssertEqual(pending, ["b"])
        try await ledger.rollupAndPrune(now: later.addingTimeInterval(40 * 86_400), detailDays: 30, retentionDays: 35)
        let expired = try await ledger.antigravityReplayFiles()
        XCTAssertTrue(expired.isEmpty)
    }

    func testDesktopRequestUsesMatchingStepDateAndPreservesOtherTimestamps() throws {
        let folder = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("conversation.db")
        let base: UInt64 = 1_796_100_000
        let expected = base + 86_400
        let relativeClock = encodeLengthDelimited(10, encodeVarintField(1, 2_000))
        let usage = encodeVarintField(2, 11)
            + encodeVarintField(3, 7)
            + encodeString(7, "model-message")
            + encodeString(11, "response")
        let outer = encodeLengthDelimited(4, usage) + encodeLengthDelimited(9, relativeClock)
        let first = Data(encodeLengthDelimited(1, outer) + encodeString(4, "model-step"))
        let unmatched = Data(encodeLengthDelimited(1, outer) + encodeString(4, "different-step"))
        let absolute = encodeTurnBlob(
            seconds: base + 100, input: 5, output: 2, cumulativeCache: 0
        )
        try writeAntigravityDB(at: url, turns: [
            TurnSpec(idx: 1, blob: first),
            TurnSpec(idx: 2, blob: unmatched),
            TurnSpec(idx: 3, blob: absolute)
        ])

        do {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let schema = """
                CREATE TABLE steps(metadata BLOB);
                CREATE TABLE trajectory_metadata_blob(id INTEGER PRIMARY KEY, data BLOB);
                """
            XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
            let metadata = encodeLengthDelimited(1, encodeVarintField(1, expected))
                + encodeString(12, "model-step")
                + encodeLengthDelimited(9, encodeString(7, "model-message"))
            let unrelated = encodeLengthDelimited(1, encodeVarintField(1, base))
                + encodeString(12, "model-step")
                + encodeLengthDelimited(9, encodeString(7, "different-message"))
            let start = encodeLengthDelimited(2, encodeVarintField(1, base))
            let rows = [
                ("INSERT INTO steps VALUES (?)", metadata),
                ("INSERT INTO steps VALUES (?)", unrelated),
                ("INSERT INTO trajectory_metadata_blob VALUES (1, ?)", start)
            ]
            for (query, bytes) in rows {
                var statement: OpaquePointer?
                XCTAssertEqual(sqlite3_prepare_v2(db, query, -1, &statement, nil), SQLITE_OK)
                defer { sqlite3_finalize(statement) }
                bytes.withUnsafeBytes {
                    _ = sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32($0.count),
                                          unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
                XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
            }
        }

        let turns = try AntigravityLiveDatabaseReader.readTurns(at: url).get()
        XCTAssertEqual(turns.map { UInt64($0.date.timeIntervalSince1970) }, [expected, base + 2, base + 100])
        XCTAssertEqual(turns.map(\.inputTokens), [11, 11, 5])

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "DROP TABLE trajectory_metadata_blob", nil, nil, nil), SQLITE_OK)
        let withoutStart = try AntigravityLiveDatabaseReader.readTurns(at: url).get()
        XCTAssertEqual(withoutStart.map { UInt64($0.date.timeIntervalSince1970) }, [expected, base + 100])
    }

    private func makeTempHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarAntigravityScannerTests-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Decoder unit tests

    func testDecoderExtractsAllFields() throws {
        let blob = encodeTurnBlob(
            seconds: 1_779_434_426,
            nanos: 571_722_000,
            systemPrompt: 1132,
            input: 2056,
            output: 245,
            cumulativeCache: 16_284,
            thoughts: 158,
            tool: 87,
            requestId: "req-001"
        )
        let turn = try XCTUnwrap(AntigravitySessionReader.decodeTurn(blob: blob))
        XCTAssertEqual(turn.inputTokens, 2056)
        XCTAssertEqual(turn.outputTokens, 245)
        XCTAssertEqual(turn.cacheReadTokens, 16_284)
        XCTAssertEqual(turn.reasoningTokens, 158)
        XCTAssertEqual(turn.visibleOutputTokens, 87)
        XCTAssertEqual(turn.requestId, "req-001")
        XCTAssertEqual(turn.model, "gemini-3-flash-a")
        XCTAssertEqual(turn.date.timeIntervalSince1970,
                       1_779_434_426 + 571_722_000.0 / 1_000_000_000,
                       accuracy: 1e-6)
    }

    func testDecoderHandlesMissingOptionalFields() throws {
        // First-turn blobs typically omit the cumulative cache field
        // and the optional thoughts / tool fields.
        let blob = encodeTurnBlob(
            seconds: 1_779_434_426,
            input: 16_738,
            output: 780,
            cumulativeCache: 0,
            requestId: "req-first"
        )
        let turn = try XCTUnwrap(AntigravitySessionReader.decodeTurn(blob: blob))
        XCTAssertEqual(turn.inputTokens, 16_738)
        XCTAssertEqual(turn.outputTokens, 780)
        XCTAssertEqual(turn.cacheReadTokens, 0)
        XCTAssertEqual(turn.reasoningTokens, 0)
        XCTAssertEqual(turn.visibleOutputTokens, 0)
        XCTAssertEqual(turn.model, "gemini-3-flash-a")
    }

    func testDecoderPrefersPreciseModelLabelOverRoutedAlias() throws {
        let blob = encodeTurnBlob(
            seconds: 1_779_434_426,
            input: 1_000,
            output: 200,
            cumulativeCache: 0,
            model: "gemini-default",
            modelEnum: "MODEL_PLACEHOLDER_M84",
            modelLabel: "Gemini 3.5 Flash (High)"
        )

        let turn = try XCTUnwrap(AntigravitySessionReader.decodeTurn(blob: blob))

        XCTAssertEqual(turn.model, "Gemini 3.5 Flash (High)")
        XCTAssertNil(turn.routedModel)
    }

    func testDecoderFallsBackToModelEnumBeforeRoutedAlias() throws {
        let blob = encodeTurnBlob(
            seconds: 1_779_434_426,
            input: 1_000,
            output: 200,
            cumulativeCache: 0,
            model: "gemini-default",
            modelEnum: "MODEL_PLACEHOLDER_M84"
        )

        let turn = try XCTUnwrap(AntigravitySessionReader.decodeTurn(blob: blob))

        XCTAssertEqual(turn.model, "MODEL_PLACEHOLDER_M84")
        XCTAssertEqual(turn.routedModel, "gemini-default")
    }

    func testDecoderKeepsLegacyBlobsWithoutModelReadable() throws {
        let blob = encodeTurnBlob(
            seconds: 1_779_434_426,
            input: 16_738,
            output: 780,
            cumulativeCache: 0,
            requestId: "req-legacy",
            model: nil
        )
        let turn = try XCTUnwrap(AntigravitySessionReader.decodeTurn(blob: blob))
        XCTAssertNil(turn.model)
        XCTAssertEqual(turn.requestId, "req-legacy")
    }

    func testDecoderRejectsTruncatedBlobs() {
        let truncated = Data([0x0A]) // tag with no length
        XCTAssertNil(AntigravitySessionReader.decodeTurn(blob: truncated))
    }

    // MARK: - End-to-end scanner tests

    func testMigrationCoversVacatedDayAndLeavesFoldedRequestInPlace() async throws {
        try await checkMigration(includeFolded: true)
    }

    func testMigrationRetainsVacatedDayUntilCompleteScan() async throws {
        try await checkMigration(includeFolded: false)
    }

    func testMigrationPreservesRotatedUsageOnVacatedDay() async throws {
        try await checkMigration(includeFolded: false, rotated: 10)
    }

    func testRotatedDestination() async throws {
        try await checkMigration(includeFolded: false, destination: 10)
    }

    func testRotatedSourceOlderUpgrade() async throws {
        try await checkMigration(includeFolded: false, rotated: 10, version: 4)
    }

    func testColdOlderUpgradeUsesLedgerDetailAndKeepsRotatedUsage() async throws {
        try await checkMigration(includeFolded: false, rotated: 10, version: 4, cold: true)
    }

    func testInterruptedMoveKeepsBothSidesAfterWindowAdvances() async throws {
        try await checkMigration(includeFolded: false, rotated: 10, cold: true, restart: true, delayed: true)
    }

    func testUnrelatedDayInMovingDatabaseRemainsVisible() async throws {
        try await checkMigration(includeFolded: false, unrelated: true)
    }

    func testInterruptedV6RepairSurvivesCacheLossAndRestart() async throws {
        try await checkMigration(includeFolded: false, rotated: 10, cold: true, restart: true)
    }

    func testOfflineSiblingDoesNotSuppressHealthyUsageDuringUpgrade() async throws {
        let home = try makeTempHome()
        defer { cleanup(home); CostUsageScanner.antigravityTurnFetcherForTesting = nil }
        let root = home.appendingPathComponent(".gemini/antigravity/conversations")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data([1]).write(to: root.appendingPathComponent("offline.pb"))
        CostUsageScanner.antigravityTurnFetcherForTesting = { _ in nil }
        let now = Date()
        try writeAntigravityDB(at: root.appendingPathComponent("healthy.db"), turns: [
            TurnSpec(idx: 1, blob: encodeTurnBlob(seconds: UInt64(now.timeIntervalSince1970),
                input: 11, output: 4, cumulativeCache: 0))
        ])
        let url = home.appendingPathComponent("cost_history.json")
        let seed = """
        {"schemaVersion":2,"calculationVersion":\(CostUsagePricing.calculationVersion),"historyCorrectionVersion":6,"entries":[]}
        """
        try seed.write(to: url, atomically: true, encoding: .utf8)
        let store = CostHistoryStore(fileURL: url)
        let result = await CostUsageScanner.scan(tool: .antigravity, homeDirectory: home.path, now: now)
        let snapshot = try XCTUnwrap(result)
        XCTAssertEqual(snapshot.scanCoverage?.isComplete, false)
        let merged = await store.mergeAndAugment(snapshot, retentionDays: 0)
        XCTAssertEqual(merged.todayTokens, 15)
    }

    func testPendingCreditCreatesAbsentDestinationAfterSourceDisappears() async throws {
        try await checkMigration(includeFolded: false, restart: true, disappear: true)
    }

    func testPendingCreditAdvancesAsDatabaseGrowsWithoutCountingTwice() async throws {
        try await checkMigration(includeFolded: false, destination: 100, restart: true, grow: true)
    }

    func testV3CounterAndDateCorrectionUsesSeparateDebitAndCredit() async throws {
        try await checkMigration(includeFolded: false, version: 4, doubled: true)
    }

    func testDatabaseReturningAfterCompletedUpgradeReopensItsOwnRepair() async throws {
        try await checkMigration(includeFolded: false, cold: true, missing: true)
    }

    func testCacheLossAppliesJournaledMoveButKeepsDayCorrectionPending() async throws {
        try await checkMigration(includeFolded: false, version: 4, cold: true, restart: true)
    }

    func testTruncatedSourceWithLedgerEvidenceBlocksWholeDayReplacement() async throws {
        try await checkMigration(includeFolded: false, version: 4, cold: true, truncated: true)
    }

    func testFailedLedgerWriteLeavesDateTransferPendingAcrossColdRetry() async throws {
        try await checkMigration(includeFolded: false, cold: true, failWrite: true)
    }

    func testCorrectsStationaryAndMovedCountersOnTheSameDay() async throws {
        try await checkMigration(includeFolded: false, version: 4, doubled: true, stationary: true)
    }

    func testOrdinaryChangedFileReopensHistoryForLateStep() async throws {
        try await checkMigration(includeFolded: false, late: true)
    }

    func testTwoLateStepsInOneSourceAcrossIncompleteScans() async throws {
        try await checkMigration(includeFolded: false, stationary: true, late: true, secondMove: true)
    }

    private func checkMigration(includeFolded: Bool, rotated: Int = 0, destination: Int = 0,
                                version: Int = 6, cold: Bool = false, restart: Bool = false,
                                delayed: Bool = false, unrelated: Bool = false,
                                disappear: Bool = false, grow: Bool = false,
                                doubled: Bool = false, missing: Bool = false, truncated: Bool = false,
                                failWrite: Bool = false, stationary: Bool = false, late: Bool = false, secondMove: Bool = false) async throws {
        defer { CostUsageScanner.antigravityTurnFetcherForTesting = nil }
        let home = try makeTempHome()
        defer { cleanup(home) }
        let directory = home.appendingPathComponent(".gemini/antigravity/conversations")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let db = directory.appendingPathComponent("reopened.db")
        let now = Date(timeIntervalSince1970: 1_779_434_500)
        let old = now.addingTimeInterval(-40 * 86_400)
        let yesterday = now.addingTimeInterval(-86_400)
        var ids = includeFolded ? ["folded", "recent", "new"] : ["recent", "new"]
        if unrelated { ids.append("other-day") }
        if stationary { ids.append("same-day") }
        try writeAntigravityDB(at: db, turns: ids.enumerated().map { index, id in
            let date = id == "other-day" ? now.addingTimeInterval(-2 * 86_400) : (id == "same-day" ? yesterday : now)
            return TurnSpec(idx: index, blob: encodeTurnBlob(
                seconds: UInt64(date.timeIntervalSince1970), input: 12, output: 3,
                cumulativeCache: 0, requestId: id
            ))
        })
        try Data().write(to: directory.appendingPathComponent("unused.db"))
        var cache = CostUsageScanCache(antigravityDBParserVersion: late ? CostUsageScanner.antigravityDBParserVersion : (doubled ? 3 : 4))
        let previous = [("folded", old), ("recent", yesterday)].map { id, date in
            CostUsageScanCache.ParsedEvent(
                date: date, model: "gemini", input: 12, output: doubled ? 6 : 3, cache: 0,
                sessionId: "reopened", messageId: id
            )
        }
        let path = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ).first { $0.lastPathComponent == db.lastPathComponent }).path
        let ledger: UsageEventLedger?
        if cold {
            ledger = try UsageEventLedger(url: home.appendingPathComponent("usage_events.sqlite3"))
            try await ledger?.ingest(UsageLedgerFixtures.batch(tool: .antigravity, path: path,
                events: [UsageLedgerFixtures.priced(previous[1])]))
            try writeAntigravityDB(at: directory.appendingPathComponent("stays.db"), turns: [
                TurnSpec(idx: 1, blob: encodeTurnBlob(seconds: UInt64(yesterday.timeIntervalSince1970),
                    input: 2, output: 1, cumulativeCache: 0, requestId: "stays"))
            ])
        } else {
            ledger = nil
            var prior = includeFolded ? previous : Array(previous.suffix(1))
            if stationary {
                prior.append(.init(date: yesterday, model: "gemini", input: 12, output: doubled ? 6 : 3,
                                   cache: 0, sessionId: "reopened", messageId: "same-day"))
            }
            cache.store(prior, for: path, mtime: now, size: 1)
            cache.save(homeDirectory: home.path, tool: .antigravity)
        }
        let retained = cold ? 3 : (stationary ? 15 : 0)
        let priorDay = (doubled ? 18 : 15) + rotated + (stationary && doubled ? 18 : retained)
        let historyURL = home.appendingPathComponent("cost_history.json")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let seed = """
        {"schemaVersion":2,"calculationVersion":\(CostUsagePricing.calculationVersion),"historyCorrectionVersion":\(late ? 7 : version),
         "entries":[{"tool":"antigravity","date":"\(formatter.string(from: now))","costUSD":0,"totalTokens":\(destination)},
                    {"tool":"antigravity","date":"\(formatter.string(from: yesterday))","costUSD":1,"totalTokens":\(priorDay)}]}
        """
        let historySeed = disappear ? seed.replacingOccurrences(
            of: #"\{"tool":"antigravity","date":"[^"]+","costUSD":0,"totalTokens":0\},"#,
            with: "", options: .regularExpression) : seed
        if disappear { XCTAssertNotEqual(historySeed, seed) }
        try historySeed.write(to: historyURL, atomically: true, encoding: .utf8)
        var store = CostHistoryStore(fileURL: historyURL)
        let initial = await store.history(for: .antigravity, days: 2, now: now)
        XCTAssertEqual(initial.days.map(\.totalTokens), [priorDay, destination])
        if missing || truncated {
            let backup = home.appendingPathComponent("held.db")
            try FileManager.default.moveItem(at: db, to: backup)
            if truncated { try Data().write(to: db) }
            let firstPass = await CostUsageScanner.scan(tool: .antigravity, homeDirectory: home.path,
                now: now, eventSink: ledger, historyStore: store)
            let prior = try XCTUnwrap(firstPass)
            XCTAssertEqual(prior.scanCoverage?.isComplete, !truncated)
            _ = await store.mergeAndAugment(prior, retentionDays: 0)
            let kept = await store.history(for: .antigravity, days: 2, now: now)
            XCTAssertEqual(kept.days.map(\.totalTokens), [18, 0])
            if truncated { try FileManager.default.removeItem(at: db) }
            try FileManager.default.moveItem(at: backup, to: db)
        }
        if failWrite {
            var handle: OpaquePointer?
            XCTAssertEqual(sqlite3_open(home.appendingPathComponent("usage_events.sqlite3").path, &handle), SQLITE_OK)
            // The ledger holds its own connection to this file and may be mid-write:
            // wait for it as the ledger itself does, rather than fail with SQLITE_BUSY.
            sqlite3_busy_timeout(handle, 5_000)
            defer { sqlite3_close(handle) }
            XCTAssertEqual(sqlite3_exec(handle, """
                CREATE TRIGGER reject_move BEFORE INSERT ON usage_events
                WHEN NEW.message_id = 'recent' BEGIN SELECT RAISE(ABORT, 'fixture'); END;
                """, nil, nil, nil), SQLITE_OK)
            let attempt = await CostUsageScanner.scan(tool: .antigravity, homeDirectory: home.path,
                now: now, eventSink: ledger, historyStore: store)
            let failed = try XCTUnwrap(attempt)
            XCTAssertEqual(failed.scanCoverage?.isComplete, false)
            _ = await store.mergeAndAugment(failed, retentionDays: 0)
            let before = await store.history(for: .antigravity, days: 2, now: now)
            XCTAssertEqual(before.days.map(\.totalTokens), [18, 0])
            XCTAssertEqual(sqlite3_exec(handle, "DROP TRIGGER reject_move", nil, nil, nil), SQLITE_OK)
            CostUsageScanCache.eraseAll(homeDirectory: home.path)
            store = CostHistoryStore(fileURL: historyURL)
        }
        if !includeFolded && !missing && !truncated && !failWrite {
            try Data([1]).write(to: directory.appendingPathComponent("offline.pb"))
            CostUsageScanner.antigravityTurnFetcherForTesting = { _ in nil }
            let partial = await CostUsageScanner.scan(tool: .antigravity, homeDirectory: home.path, now: now, eventSink: ledger, historyStore: store)
            XCTAssertEqual(partial?.scanCoverage?.isComplete, false)
            if unrelated {
                _ = await store.mergeAndAugment(try XCTUnwrap(partial), retentionDays: 0)
                let during = await store.history(for: .antigravity, days: 3, now: now)
                XCTAssertEqual(during.days.map(\.totalTokens), [15, 15, 0])
            }
            if restart {
                CostUsageScanCache.eraseAll(homeDirectory: home.path)
                store = CostHistoryStore(fileURL: historyURL)
            } else {
                _ = await store.mergeAndAugment(try XCTUnwrap(partial), retentionDays: 0)
            }
            CostUsageScanner.antigravityTurnFetcherForTesting = { _ in [] }
        }
        if secondMove {
            try FileManager.default.removeItem(at: db)
            try writeAntigravityDB(at: db, turns: ["recent", "new", "same-day"].enumerated().map { index, id in
                TurnSpec(idx: index, blob: encodeTurnBlob(seconds: UInt64(now.timeIntervalSince1970),
                    input: 12, output: 3, cumulativeCache: 0, requestId: id))
            })
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: db.path)
        }
        if disappear || grow { try FileManager.default.removeItem(at: db) }
        if grow {
            try writeAntigravityDB(at: db, turns: ["recent", "new", "appended"].enumerated().map { index, id in
                TurnSpec(idx: index, blob: encodeTurnBlob(seconds: UInt64(now.timeIntervalSince1970),
                    input: 12, output: 3, cumulativeCache: 0, requestId: id))
            })
        }
        let target = grow || secondMove ? 45 : 30
        let remaining = secondMove ? 0 : retained
        let retry = delayed ? Calendar.current.date(byAdding: .day, value: 30, to: now)! : now
        for pass in 1...2 {
            let result = await CostUsageScanner.scan(tool: .antigravity, homeDirectory: home.path, now: retry, eventSink: ledger, historyStore: store)
            let snapshot = try XCTUnwrap(result)
            XCTAssertEqual(snapshot.todayTokens, delayed || disappear ? 0 : target)
            XCTAssertEqual(snapshot.allTimeTokens, disappear ? 0 : (includeFolded || unrelated ? 45 : target + remaining))
            _ = await store.mergeAndAugment(snapshot, retentionDays: 0)
            let history = await store.history(for: .antigravity, days: 2, now: now)
            XCTAssertEqual(history.days.map(\.totalTokens), [rotated + remaining, target + destination])
            let coverage = try XCTUnwrap(snapshot.scanCoverage)
            XCTAssertEqual(coverage.isComplete, !restart && !failWrite)
            if restart || failWrite { XCTAssertEqual(coverage.liveSourcesComplete, true) }
            if pass == 1 && !delayed && !disappear {
                XCTAssertTrue(coverage.coveredDays.contains(Calendar.current.startOfDay(for: yesterday)))
            }
        }
        if restart && version < 5 {
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: historyURL)) as? [String: Any])
            XCTAssertTrue((raw["pendingRecentDayReplacements"] as? [String])?.contains("antigravity") == true)
            XCTAssertNil(raw["pendingStepMoves"])
        }
    }

    func testSingleConversationFlowsThroughScanner() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }

        let convDir = home
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity", isDirectory: true)
            .appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let now = Date(timeIntervalSince1970: 1_779_434_500)
        let dbURL = convDir.appendingPathComponent("synthetic-trajectory.db")
        let base = UInt64(now.addingTimeInterval(-600).timeIntervalSince1970)

        try writeAntigravityDB(at: dbURL, turns: [
            TurnSpec(idx: 0, blob: encodeTurnBlob(
                seconds: base + 0,
                input: 16_738, output: 780,
                cumulativeCache: 0, thoughts: 705, tool: 75
            )),
            TurnSpec(idx: 1, blob: encodeTurnBlob(
                seconds: base + 5,
                input: 2056, output: 245,
                cumulativeCache: 16_284, thoughts: 158, tool: 87
            )),
            TurnSpec(idx: 2, blob: encodeTurnBlob(
                seconds: base + 10,
                input: 9_203, output: 250,
                cumulativeCache: 16_306, thoughts: 175, tool: 75
            ))
        ])

        let snapshot = await CostUsageScanner.scan(
            tool: .antigravity,
            homeDirectory: home.path,
            now: now
        )
        let snap = try XCTUnwrap(snapshot)
        XCTAssertEqual(snap.jsonlFilesFound, 1)
        // Per-request totals fed to the aggregator. Field 3 is the whole
        // output (9 + 10 are its reasoning and visible parts, never added
        // again) and field 5 the request's own cache read:
        //   idx 0: input 16738, output 780, cache 0
        //   idx 1: input  2056, output 245, cache 16284
        //   idx 2: input  9203, output 250, cache 16306
        // Total tokens (input+output+cache): 17518 + 18585 + 25759 = 61862
        XCTAssertEqual(snap.allTimeTokens, 61_862)
        // All turns are within the last 7 days from `now`.
        XCTAssertEqual(snap.last7DaysTokens, 61_862)
        XCTAssertEqual(snap.modelBreakdowns.map(\.modelName), ["gemini-3-flash-a"])
        XCTAssertGreaterThan(snap.allTimeCostUSD, 0)
    }

    /// Field 5 is each request's own cache read, not a running pool: it is
    /// counted as it stands, including after it falls back to 0. The old
    /// difference rule read 300, 120, 0, 250 as 300 + 0 + 0 + 250 = 550.
    func testCacheReadIsPerRequestIncludingDropsToZero() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let convDir = home
            .appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let now = Date(timeIntervalSince1970: 1_779_434_500)
        let base = UInt64(now.addingTimeInterval(-600).timeIntervalSince1970)
        try writeAntigravityDB(at: convDir.appendingPathComponent("long.db"), turns: [
            TurnSpec(idx: 0, blob: encodeTurnBlob(seconds: base + 0, input: 1, output: 0, cumulativeCache: 300)),
            TurnSpec(idx: 1, blob: encodeTurnBlob(seconds: base + 1, input: 1, output: 0, cumulativeCache: 120)),
            TurnSpec(idx: 2, blob: encodeTurnBlob(seconds: base + 2, input: 1, output: 0, cumulativeCache: 0)),
            TurnSpec(idx: 3, blob: encodeTurnBlob(seconds: base + 3, input: 1, output: 0, cumulativeCache: 250))
        ])

        let snapshot = await CostUsageScanner.scan(
            tool: .antigravity, homeDirectory: home.path, now: now
        )
        let snap = try XCTUnwrap(snapshot)
        // input 4 × 1; cache 300 + 120 + 0 + 250 = 670.
        XCTAssertEqual(snap.allTimeTokens, 674)
    }

    /// Output is field 3; the reasoning / visible split only stands in for
    /// it on a record that lacks it.
    func testOutputFallsBackToItsPartsOnlyWhenFieldThreeIsMissing() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let convDir = home
            .appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let now = Date(timeIntervalSince1970: 1_779_434_500)
        let base = UInt64(now.addingTimeInterval(-600).timeIntervalSince1970)
        try writeAntigravityDB(at: convDir.appendingPathComponent("split.db"), turns: [
            // Field 3 present: 9 + 10 are its parts.
            TurnSpec(idx: 0, blob: encodeTurnBlob(
                seconds: base, input: 10, output: 100, cumulativeCache: 0, thoughts: 60, tool: 40
            )),
            // Field 3 zero, parts present: their sum is the output.
            TurnSpec(idx: 1, blob: encodeTurnBlob(
                seconds: base + 1, input: 10, output: 0, cumulativeCache: 0, thoughts: 30, tool: 70
            ))
        ])

        let snapshot = await CostUsageScanner.scan(
            tool: .antigravity, homeDirectory: home.path, now: now
        )
        let snap = try XCTUnwrap(snapshot)
        XCTAssertEqual(snap.allTimeTokens, 10 + 100 + 10 + 100)
    }

    /// A cache cooked by the v3 reader (output doubled) is replayed by
    /// nothing: the version bump re-reads the database once.
    func testFieldSemanticsParserBumpReparsesDoubledOutput() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let convDir = home
            .appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_779_434_500)
        let eventDate = now.addingTimeInterval(-600)
        let dbURL = convDir.appendingPathComponent("doubled.db")
        try writeAntigravityDB(at: dbURL, turns: [
            TurnSpec(idx: 0, blob: encodeTurnBlob(
                seconds: UInt64(eventDate.timeIntervalSince1970),
                input: 1_000, output: 200, cumulativeCache: 0, thoughts: 150, tool: 50
            ))
        ])
        let attributes = try FileManager.default.attributesOfItem(atPath: dbURL.path)
        let mtime = try XCTUnwrap(attributes[.modificationDate] as? Date)
        let size = try XCTUnwrap((attributes[.size] as? NSNumber)?.int64Value)
        let scannedPath = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: convDir, includingPropertiesForKeys: nil).first
        ).path
        var cache = CostUsageScanCache(antigravityDBParserVersion: 3)
        cache.store([CostUsageScanCache.ParsedEvent(
            date: eventDate, model: "gemini-3-flash-a", input: 1_000, output: 400, cache: 0,
            sessionId: "doubled"
        )], for: scannedPath, mtime: mtime, size: size)
        cache.save(homeDirectory: home.path, tool: .antigravity)

        let snapshot = await CostUsageScanner.scan(tool: .antigravity, homeDirectory: home.path, now: now)
        XCTAssertEqual(try XCTUnwrap(snapshot).allTimeTokens, 1_200)
        XCTAssertEqual(
            CostUsageScanCache.load(homeDirectory: home.path, tool: .antigravity).antigravityDBParserVersion,
            CostUsageScanner.antigravityDBParserVersion
        )
    }

    /// A `.pb` conversation the language server could not be asked about
    /// was not read: the pass is incomplete, so a readable conversation's
    /// part of the day is never taken for the whole of it by a correction.
    func testUnreachableLanguageServerMakesThePassIncomplete() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        defer { CostUsageScanner.antigravityTurnFetcherForTesting = nil }
        let convDir = home
            .appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_779_434_500)
        let base = UInt64(now.addingTimeInterval(-600).timeIntervalSince1970)
        try writeAntigravityDB(at: convDir.appendingPathComponent("readable.db"), turns: [
            TurnSpec(idx: 0, blob: encodeTurnBlob(seconds: base, input: 10, output: 5, cumulativeCache: 0))
        ])
        try Data([0x00, 0x01, 0x02]).write(to: convDir.appendingPathComponent("opaque.pb"))

        CostUsageScanner.antigravityTurnFetcherForTesting = { _ in nil }
        let unreachable = await CostUsageScanner.scan(tool: .antigravity, homeDirectory: home.path, now: now)
        XCTAssertEqual(unreachable?.scanCoverage?.isComplete, false)

        CostUsageScanner.antigravityTurnFetcherForTesting = { _ in [] }
        let reachable = await CostUsageScanner.scan(tool: .antigravity, homeDirectory: home.path, now: now)
        XCTAssertEqual(reachable?.scanCoverage?.isComplete, true)
    }

    /// Turns still in a live conversation's `-wal` (not yet checkpointed
    /// into the main file) are read; the reader never writes the store.
    func testTurnsStillInTheWriteAheadLogAreCounted() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_779_434_500)
        let base = UInt64(now.addingTimeInterval(-600).timeIntervalSince1970)
        let url = convDir.appendingPathComponent("live.db")
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &writer), SQLITE_OK)
        defer { sqlite3_close_v2(writer) }
        XCTAssertEqual(sqlite3_exec(writer, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(writer, "CREATE TABLE gen_metadata(idx integer PRIMARY KEY, data blob, size integer NOT NULL DEFAULT 0)", nil, nil, nil), SQLITE_OK)
        let blob = encodeTurnBlob(seconds: base, input: 300, output: 20, cumulativeCache: 0)
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(writer, "INSERT INTO gen_metadata(idx, data, size) VALUES (0, ?, ?)", -1, &statement, nil), SQLITE_OK)
        blob.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(statement, 1, raw.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        sqlite3_bind_int64(statement, 2, sqlite3_int64(blob.count))
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
        sqlite3_finalize(statement)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path + "-wal"))

        let snapshot = await CostUsageScanner.scan(tool: .antigravity, homeDirectory: home.path, now: now)
        XCTAssertEqual(snapshot?.allTimeTokens, 320)
    }

    func testScannerIgnoresUnrelatedExtensions() async throws {
        // Only `.db` and `.pb` conversation files are recognized; other
        // files in the conversations directory (transcripts, SQLite
        // sidecars) are ignored and contribute nothing.
        let home = try makeTempHome()
        defer { cleanup(home) }
        let convDir = home
            .appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        try Data().write(to: convDir.appendingPathComponent("bar.txt"))
        try Data("{}".utf8).write(to: convDir.appendingPathComponent("notes.json"))
        try Data().write(to: convDir.appendingPathComponent("trajectory.db-wal"))

        let snapshot = await CostUsageScanner.scan(
            tool: .antigravity,
            homeDirectory: home.path,
            now: Date()
        )
        let snap = try XCTUnwrap(snapshot)
        XCTAssertEqual(snap.jsonlFilesFound, 0)
        XCTAssertEqual(snap.allTimeTokens, 0)
    }

    func testScansDatabaseInCliConversationsDir() async throws {
        // CLI conversations live under `antigravity-cli/conversations`,
        // which the scanner now covers alongside the IDE directory.
        let home = try makeTempHome()
        defer { cleanup(home) }
        let convDir = home
            .appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let now = Date(timeIntervalSince1970: 1_779_434_500)
        let base = UInt64(now.addingTimeInterval(-600).timeIntervalSince1970)
        try writeAntigravityDB(at: convDir.appendingPathComponent("cli-trajectory.db"), turns: [
            TurnSpec(idx: 0, blob: encodeTurnBlob(
                seconds: base, input: 1_000, output: 200, cumulativeCache: 0
            ))
        ])

        let snapshot = await CostUsageScanner.scan(
            tool: .antigravity,
            homeDirectory: home.path,
            now: now
        )
        let snap = try XCTUnwrap(snapshot)
        XCTAssertEqual(snap.jsonlFilesFound, 1)
        XCTAssertEqual(snap.allTimeTokens, 1_200)
        XCTAssertGreaterThan(snap.allTimeCostUSD, 0)
    }

    func testPrefersDatabaseOverProtobufSibling() async throws {
        // When a cascade has both a populated `.db` and a `.pb` sibling
        // (the 0-byte-db / large-pb shape never happens here because the
        // db has turns), the offline decode wins and the `.pb` is not
        // probed — no double counting, no language-server round trip.
        let home = try makeTempHome()
        defer { cleanup(home) }
        let convDir = home
            .appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let now = Date(timeIntervalSince1970: 1_779_434_500)
        let base = UInt64(now.addingTimeInterval(-600).timeIntervalSince1970)
        try writeAntigravityDB(at: convDir.appendingPathComponent("paired.db"), turns: [
            TurnSpec(idx: 0, blob: encodeTurnBlob(
                seconds: base, input: 4_000, output: 600, cumulativeCache: 0
            ))
        ])
        try Data([0x00, 0x01, 0x02]).write(to: convDir.appendingPathComponent("paired.pb"))

        let snapshot = await CostUsageScanner.scan(
            tool: .antigravity,
            homeDirectory: home.path,
            now: now
        )
        let snap = try XCTUnwrap(snapshot)
        // Only the `.db` is counted; the `.pb` sibling is skipped.
        XCTAssertEqual(snap.jsonlFilesFound, 1)
        XCTAssertEqual(snap.allTimeTokens, 4_600)
    }

    func testScannerUsesEmbeddedModelLabelAndRepricesRoutedAlias() async throws {
        PricingResolver.testOverride = PricingHardcoded.fallback
        defer { PricingResolver.testOverride = nil }
        let home = try makeTempHome()
        defer { cleanup(home) }
        let convDir = home
            .appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let now = Date(timeIntervalSince1970: 1_779_434_500)
        let base = UInt64(now.addingTimeInterval(-600).timeIntervalSince1970)
        try writeAntigravityDB(at: convDir.appendingPathComponent("precise-model.db"), turns: [
            TurnSpec(idx: 0, blob: encodeTurnBlob(
                seconds: base,
                input: 1_000_000,
                output: 0,
                cumulativeCache: 0,
                model: "gemini-default",
                modelEnum: "MODEL_PLACEHOLDER_M84",
                modelLabel: "Gemini 3 Flash (High)"
            ))
        ])

        let snapshot = await CostUsageScanner.scan(
            tool: .antigravity,
            homeDirectory: home.path,
            now: now
        )
        let snap = try XCTUnwrap(snapshot)

        XCTAssertEqual(snap.modelBreakdowns.map(\.modelName), ["Gemini 3 Flash (High)"])
        XCTAssertGreaterThan(snap.allTimeCostUSD, 0)
        XCTAssertLessThan(snap.allTimeCostUSD, 1.0)
    }

    func testUnknownModelEnumUsesRoutedAliasUntilLabelIsLearned() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let convDir = home
            .appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let now = Date(timeIntervalSince1970: 1_779_434_500)
        let base = UInt64(now.addingTimeInterval(-600).timeIntervalSince1970)
        let dbURL = convDir.appendingPathComponent("enum-fallback.db")
        try writeAntigravityDB(at: dbURL, turns: [
            TurnSpec(idx: 0, blob: encodeTurnBlob(
                seconds: base,
                input: 1_000_000,
                output: 0,
                cumulativeCache: 0,
                model: "gemini-3-flash-a",
                modelEnum: "MODEL_PLACEHOLDER_M84"
            ))
        ])

        let firstResult = await CostUsageScanner.scan(
            tool: .antigravity,
            homeDirectory: home.path,
            now: now
        )
        let first = try XCTUnwrap(firstResult)
        XCTAssertEqual(first.modelBreakdowns.map(\.modelName), ["gemini-3-flash-a"])
        XCTAssertGreaterThan(first.allTimeCostUSD, 0)
        XCTAssertLessThan(first.allTimeCostUSD, 3.0)

        let scannedDBPath = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(
                at: convDir,
                includingPropertiesForKeys: nil
            ).first
        ).path
        let decodedCache = CostUsageScanCache.load(
            homeDirectory: home.path, tool: .antigravity
        )
        XCTAssertEqual(
            decodedCache.entries.keys.sorted(),
            [CostUsageScanCache.entryKey(for: scannedDBPath)]
        )
        let cached = decodedCache.lastKnownEvents(for: scannedDBPath)?.first
        XCTAssertEqual(cached?.model, "MODEL_PLACEHOLDER_M84")
        XCTAssertEqual(cached?.modelFallback, "gemini-3-flash-a")

        AntigravityModelLabelStore(labels: [
            "MODEL_PLACEHOLDER_M84": "Gemini 3.5 Flash (High)"
        ]).save(homeDirectory: home.path)

        let secondResult = await CostUsageScanner.scan(
            tool: .antigravity,
            homeDirectory: home.path,
            now: now
        )
        let second = try XCTUnwrap(secondResult)
        XCTAssertEqual(second.modelBreakdowns.map(\.modelName), ["Gemini 3.5 Flash (High)"])
    }

    func testModelParserMigrationReparsesOnlyDatabaseEvents() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let convDir = home
            .appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let now = Date(timeIntervalSince1970: 1_779_434_500)
        let eventDate = now.addingTimeInterval(-600)
        let dbURL = convDir.appendingPathComponent("cached-model.db")
        try writeAntigravityDB(at: dbURL, turns: [
            TurnSpec(idx: 0, blob: encodeTurnBlob(
                seconds: UInt64(eventDate.timeIntervalSince1970),
                input: 1_000,
                output: 200,
                cumulativeCache: 0,
                model: "gemini-default",
                modelEnum: "MODEL_PLACEHOLDER_M84",
                modelLabel: "Gemini 3.5 Flash (High)"
            ))
        ])

        let attributes = try FileManager.default.attributesOfItem(atPath: dbURL.path)
        let mtime = try XCTUnwrap(attributes[.modificationDate] as? Date)
        let size = try XCTUnwrap((attributes[.size] as? NSNumber)?.int64Value)
        let scannedDBPath = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(
                at: convDir,
                includingPropertiesForKeys: nil
            ).first
        ).path
        let staleEvent = CostUsageScanCache.ParsedEvent(
            date: eventDate,
            model: "gemini-default",
            input: 1_000,
            output: 200,
            cache: 0,
            sessionId: "cached-model"
        )
        var cache = CostUsageScanCache(antigravityDBParserVersion: 1)
        cache.store([staleEvent], for: scannedDBPath, mtime: mtime, size: size)
        cache.save(homeDirectory: home.path, tool: .antigravity)

        let snapshot = await CostUsageScanner.scan(
            tool: .antigravity,
            homeDirectory: home.path,
            now: now
        )
        let snap = try XCTUnwrap(snapshot)
        let migratedCache = CostUsageScanCache.load(
            homeDirectory: home.path,
            tool: .antigravity
        )

        XCTAssertEqual(snap.modelBreakdowns.map(\.modelName), ["Gemini 3.5 Flash (High)"])
        XCTAssertEqual(
            migratedCache.antigravityDBParserVersion,
            CostUsageScanner.antigravityDBParserVersion
        )
    }

    func testModelParserMigrationRetriesDatabaseAfterTemporaryReadFailure() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let convDir = home
            .appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let now = Date(timeIntervalSince1970: 1_779_434_500)
        let eventDate = now.addingTimeInterval(-600)
        let dbURL = convDir.appendingPathComponent("temporarily-unreadable.db")
        try Data("not-a-sqlite-database".utf8).write(to: dbURL)

        let attributes = try FileManager.default.attributesOfItem(atPath: dbURL.path)
        let mtime = try XCTUnwrap(attributes[.modificationDate] as? Date)
        let size = try XCTUnwrap((attributes[.size] as? NSNumber)?.int64Value)
        let scannedDBPath = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(
                at: convDir,
                includingPropertiesForKeys: nil
            ).first
        ).path
        let staleEvent = CostUsageScanCache.ParsedEvent(
            date: eventDate,
            model: "gemini-default",
            input: 1_000,
            output: 200,
            cache: 0,
            sessionId: "temporarily-unreadable"
        )
        var cache = CostUsageScanCache(antigravityDBParserVersion: 1)
        cache.store([staleEvent], for: scannedDBPath, mtime: mtime, size: size)
        cache.save(homeDirectory: home.path, tool: .antigravity)

        let failedMigrationResult = await CostUsageScanner.scan(
            tool: .antigravity,
            homeDirectory: home.path,
            now: now
        )
        let failedMigration = try XCTUnwrap(failedMigrationResult)
        XCTAssertEqual(failedMigration.modelBreakdowns.map(\.modelName), ["gemini-default"])
        XCTAssertEqual(
            CostUsageScanCache.load(homeDirectory: home.path, tool: .antigravity)
                .antigravityDBParserVersion,
            1
        )

        try FileManager.default.removeItem(at: dbURL)
        try writeAntigravityDB(at: dbURL, turns: [
            TurnSpec(idx: 0, blob: encodeTurnBlob(
                seconds: UInt64(eventDate.timeIntervalSince1970),
                input: 1_000,
                output: 200,
                cumulativeCache: 0,
                model: "gemini-default",
                modelLabel: "Gemini 3.5 Flash (High)"
            ))
        ])

        let recoveredMigrationResult = await CostUsageScanner.scan(
            tool: .antigravity,
            homeDirectory: home.path,
            now: now
        )
        let recoveredMigration = try XCTUnwrap(recoveredMigrationResult)
        XCTAssertEqual(
            recoveredMigration.modelBreakdowns.map(\.modelName),
            ["Gemini 3.5 Flash (High)"]
        )
        XCTAssertEqual(
            CostUsageScanCache.load(homeDirectory: home.path, tool: .antigravity)
                .antigravityDBParserVersion,
            CostUsageScanner.antigravityDBParserVersion
        )
    }

    func testModelParserVersionRoundTripPreservesOpaqueProtobufCache() throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let convDir = home
            .appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let eventDate = Date(timeIntervalSince1970: 1_779_433_900)
        let pbURL = convDir.appendingPathComponent("opaque.pb")
        try Data([0x00, 0x01, 0x02]).write(to: pbURL)

        let attributes = try FileManager.default.attributesOfItem(atPath: pbURL.path)
        let mtime = try XCTUnwrap(attributes[.modificationDate] as? Date)
        let size = try XCTUnwrap((attributes[.size] as? NSNumber)?.int64Value)
        let cachedEvent = CostUsageScanCache.ParsedEvent(
            date: eventDate,
            model: "gemini-default",
            input: 1_000,
            output: 200,
            cache: 0,
            sessionId: "opaque"
        )
        var cache = CostUsageScanCache(antigravityDBParserVersion: 1)
        cache.store([cachedEvent], for: pbURL.path, mtime: mtime, size: size)
        cache.save(homeDirectory: home.path, tool: .antigravity)
        var migratedCache = CostUsageScanCache.load(
            homeDirectory: home.path,
            tool: .antigravity
        )
        XCTAssertEqual(migratedCache.antigravityDBParserVersion, 1)
        XCTAssertEqual(
            migratedCache.reusable(for: pbURL.path, mtime: mtime, size: size)?.count,
            1
        )
        migratedCache.antigravityDBParserVersion = 2
        migratedCache.save(homeDirectory: home.path, tool: .antigravity)

        var reloadedCache = CostUsageScanCache.load(
            homeDirectory: home.path,
            tool: .antigravity
        )

        XCTAssertEqual(reloadedCache.antigravityDBParserVersion, 2)
        XCTAssertEqual(
            reloadedCache.reusable(for: pbURL.path, mtime: mtime, size: size)?.first?.model,
            "gemini-default"
        )
    }

    /// AntiGravity is billed at the real list price of the model it ran —
    /// the Gemini row a label names, the effort suffix dropped — and a model
    /// no list knows stays unpriced rather than taking a stand-in rate.
    func testAntigravityIsPricedAtTheNamedModelsListPrice() throws {
        let gemini = PricingHardcoded.fallback.providers.gemini.models
        let flash = try XCTUnwrap(gemini["gemini-3-flash"])
        let cost = try XCTUnwrap(CostUsagePricing.antigravityCostUSD(
            model: "Gemini 3 Flash (High)",
            inputTokens: 1_000_000,
            cacheReadInputTokens: 0,
            cacheCreationInputTokens: 0,
            outputTokens: 0,
            dataSet: PricingHardcoded.fallback
        ))
        XCTAssertEqual(cost, flash.input * 1_000_000, accuracy: 1e-9)
        XCTAssertNil(CostUsagePricing.antigravityCostUSD(
            model: "antigravity-default", inputTokens: 1_000_000, cacheReadInputTokens: 0,
            cacheCreationInputTokens: 0, outputTokens: 0, dataSet: PricingHardcoded.fallback
        ))
        XCTAssertNil(CostUsagePricing.antigravityCostUSD(
            model: "MODEL_PLACEHOLDER_M999", inputTokens: 1_000_000, cacheReadInputTokens: 0,
            cacheCreationInputTokens: 0, outputTokens: 0, dataSet: PricingHardcoded.fallback
        ))
    }

    /// A label that names no price row is stored under the routed id, which
    /// is the price list's own key, with the label's effort kept. A label
    /// that prices stays as it is, and a routed alias that names no row
    /// (`gemini-default`) is never used.
    func testLabelWithoutAPriceRowIsStoredUnderItsRoutedID() throws {
        let neon = PricingDataSet.GeminiEntry(input: 3e-6, output: 9e-6, cacheRead: 3e-7)
        let prices = Self.pricingWithGemini(["gemini-4-neon": neon, "gemini-5-neon": neon])
        func name(_ label: String, _ routed: String?) -> String {
            CostUsagePricing.antigravityStoredName(label: label, routed: routed, dataSet: prices)
        }
        XCTAssertEqual(name("Gemini Neon (Medium)", "gemini-4-neon"), "Gemini 4 Neon (Medium)")
        XCTAssertEqual(name("Gemini Neon", "gemini-4-neon"), "Gemini 4 Neon")
        XCTAssertEqual(UsageModelNaming.canonicalDisplayName(name("Gemini Neon (Medium)", "gemini-4-neon")),
                       "gemini-4-neon-medium")
        XCTAssertEqual(name("Gemini 4 Neon (Medium)", "gemini-4-neon"), "Gemini 4 Neon (Medium)")
        XCTAssertEqual(name("Gemini Neon (Medium)", "gemini-default"), "Gemini Neon (Medium)")
        XCTAssertEqual(name("Gemini Neon (Medium)", "gemini-4-neon-a"), "Gemini Neon (Medium)")
        XCTAssertEqual(name("Gemini Neon (Medium)", nil), "Gemini Neon (Medium)")
        XCTAssertEqual(name("MODEL_PLACEHOLDER_M999", "gemini-default"), "gemini-default")
        let cost = try XCTUnwrap(CostUsagePricing.antigravityCostUSD(
            model: "Gemini 4 Neon (Medium)", inputTokens: 1_000_000, cacheReadInputTokens: 0,
            cacheCreationInputTokens: 0, outputTokens: 0, dataSet: prices))
        XCTAssertEqual(cost, 3, accuracy: 1e-9)
        XCTAssertNil(CostUsagePricing.antigravityCostUSD(
            model: "Gemini Neon (Medium)", inputTokens: 1_000_000, cacheReadInputTokens: 0,
            cacheCreationInputTokens: 0, outputTokens: 0, dataSet: prices))
    }

    /// A ledger written before requests took their routed model's name holds
    /// rows under the label that no longer prices. An unchanged database is
    /// ingested once more, and the row is replaced, not doubled.
    func testUnchangedDatabaseIsReingestedUnderTheExactModelName() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("usage_events.sqlite3")
        let now = Date(timeIntervalSince1970: 1_798_000_000)
        let path = folder.appendingPathComponent("conversation.db").path
        func batch(model: String, cost: Int64?) -> UsageEventFileBatch {
            let event = UsageLedgerFixtures.event(date: now.addingTimeInterval(-3_600), model: model, input: 11, output: 7,
                                                  sessionId: "conversation", messageId: "response", harness: .antigravity)
            return UsageEventFileBatch(tool: .antigravity, filePath: path, mtime: now, size: 4_096,
                                       events: [PricedUsageEvent(event: event, costMicros: cost)])
        }
        let filter = UsageLedgerFixtures.wideFilter(around: now)
        do {
            let ledger = try UsageEventLedger(url: url)
            try await ledger.ingest(batch(model: "Gemini Neon (Medium)", cost: nil))
            // Same fingerprint, so a second ingest is skipped: the old name stays.
            try await ledger.ingest(batch(model: "Gemini 4 Neon (Medium)", cost: 60))
            let stale = try await ledger.requestPage(filter, after: nil, pageSize: 10, includeTotal: false)
            XCTAssertEqual(stale.rows.map(\.model), ["Gemini Neon (Medium)"])
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        sqlite3_busy_timeout(db, 5_000)
        XCTAssertEqual(sqlite3_exec(db, "DELETE FROM ledger_meta WHERE key = 'antigravity_routed_model_v1'", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let reopened = try UsageEventLedger(url: url)
        try await reopened.ingest(batch(model: "Gemini 4 Neon (Medium)", cost: 60))
        let page = try await reopened.requestPage(filter, after: nil, pageSize: 10, includeTotal: false)
        XCTAssertEqual(page.rows.map(\.model), ["Gemini 4 Neon (Medium)"])
        XCTAssertEqual(page.rows.first?.costMicros, 60)
    }

    /// The live reader keeps the routed id the decoder drops beside a label.
    func testLiveReaderKeepsTheRoutedIDBesideALabel() throws {
        let blob = encodeTurnBlob(seconds: 1_779_434_426, input: 1_000, output: 200, cumulativeCache: 0,
                                  model: "gemini-4-neon", modelEnum: "MODEL_PLACEHOLDER_M533",
                                  modelLabel: "Gemini Neon (Medium)")
        let turn = try XCTUnwrap(AntigravitySessionReader.decodeTurn(blob: blob))
        XCTAssertNil(turn.routedModel)
        let kept = AntigravityLiveDatabaseReader.withRoutedModel(turn, blob: blob)
        XCTAssertEqual(kept.model, "Gemini Neon (Medium)")
        XCTAssertEqual(kept.routedModel, "gemini-4-neon")
    }

    /// The bundled table plus Gemini rows the bundle may not have yet, at
    /// fixed synthetic rates, so a test never depends on this machine's
    /// refreshed pricing cache.
    static func pricingWithGemini(_ extra: [String: PricingDataSet.GeminiEntry]) -> PricingDataSet {
        let base = PricingHardcoded.fallback
        return PricingDataSet(
            schemaVersion: base.schemaVersion,
            updatedAt: "test-fixed",
            calculationVersion: base.calculationVersion,
            providers: .init(
                codex: base.providers.codex,
                claude: base.providers.claude,
                gemini: .init(
                    displayName: base.providers.gemini.displayName,
                    models: base.providers.gemini.models.merging(extra) { _, new in new }
                ),
                grok: base.providers.grok,
                antigravity: base.providers.antigravity,
                muse: base.providers.muse,
                mistral: base.providers.mistral,
                cognition: base.providers.cognition
            )
        )
    }

    func testResolvesPlaceholderModelNameAndReprices() async throws {
        PricingResolver.testOverride = Self.pricingWithGemini([
            "gemini-3.5-flash": .init(input: 1.5e-6, output: 9e-6, cacheRead: 1.5e-7)
        ])
        defer { PricingResolver.testOverride = nil }
        let home = try makeTempHome()
        defer { cleanup(home) }
        // Seed the label store: placeholder id -> real Flash label.
        AntigravityModelLabelStore(labels: ["MODEL_PLACEHOLDER_M132": "Gemini 3.5 Flash (High)"])
            .save(homeDirectory: home.path)

        let convDir = home
            .appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_779_434_500)
        let base = UInt64(now.addingTimeInterval(-600).timeIntervalSince1970)
        try writeAntigravityDB(at: convDir.appendingPathComponent("conv.db"), turns: [
            TurnSpec(idx: 0, blob: encodeTurnBlob(
                seconds: base, input: 1_000_000, output: 0, cumulativeCache: 0,
                model: "MODEL_PLACEHOLDER_M132"
            ))
        ])

        let snapshot = await CostUsageScanner.scan(tool: .antigravity, homeDirectory: home.path, now: now)
        let snap = try XCTUnwrap(snapshot)
        // Name resolved to the real label, not the raw placeholder.
        XCTAssertEqual(snap.modelBreakdowns.map(\.modelName), ["Gemini 3.5 Flash (High)"])
        // Priced at the resolved label's Gemini row: 1M input at $1.5 / Mtok.
        XCTAssertEqual(snap.allTimeCostUSD, 1.5, accuracy: 1e-9)
    }

    func testKeepsRawModelIdWhenNoLabelKnown() async throws {
        let home = try makeTempHome()
        defer { cleanup(home) }
        let convDir = home
            .appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_779_434_500)
        let base = UInt64(now.addingTimeInterval(-600).timeIntervalSince1970)
        try writeAntigravityDB(at: convDir.appendingPathComponent("conv.db"), turns: [
            TurnSpec(idx: 0, blob: encodeTurnBlob(
                seconds: base, input: 1_000, output: 100, cumulativeCache: 0,
                model: "MODEL_PLACEHOLDER_M999"
            ))
        ])
        let snapshot = await CostUsageScanner.scan(tool: .antigravity, homeDirectory: home.path, now: now)
        let snap = try XCTUnwrap(snapshot)
        XCTAssertEqual(snap.modelBreakdowns.map(\.modelName), ["MODEL_PLACEHOLDER_M999"])
    }
}
