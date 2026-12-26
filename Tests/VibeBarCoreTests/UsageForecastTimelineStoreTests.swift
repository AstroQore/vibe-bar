import SQLite3
import XCTest
@testable import VibeBarCore

final class UsageForecastTimelineStoreTests: XCTestCase {
    private var tempURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempURL = try makeTemporaryVibeBarHome().appendingPathComponent("forecast_timeline.sqlite3")
    }

    private func observation(
        bucketId: String,
        projected: Double,
        lower: Double? = nil,
        upper: Double? = nil,
        windowSeconds: Int? = 604_800,
        resetAt: Date? = Date(timeIntervalSince1970: 1_780_100_000)
    ) -> BucketForecastObservation {
        BucketForecastObservation(
            bucketId: bucketId,
            resetAt: resetAt,
            rawWindowSeconds: windowSeconds,
            projectedUsedPercent: projected,
            projectedUsedLowerPercent: lower ?? max(0, projected - 8),
            projectedUsedUpperPercent: upper ?? projected + 8
        )
    }

    func testRecordsEveryBucketWithAdaptiveSlots() async {
        let store = UsageForecastTimelineStore(fileURL: tempURL)
        let now = Date(timeIntervalSince1970: 1_780_000_123)
        await store.observe(
            [
                observation(bucketId: "five_hour", projected: 71, windowSeconds: 18_000),
                observation(bucketId: "weekly", projected: 44),
                observation(bucketId: "weekly_fable", projected: 12)
            ],
            accountId: "acct-1",
            tool: .claude,
            now: now
        )

        let five = await store.points(accountId: "acct-1", bucketId: "five_hour")
        XCTAssertEqual(five.count, 1)
        XCTAssertEqual(five.first?.projectedUsedPercent, 71)
        XCTAssertEqual(
            five.first?.slotStart,
            UsageTimelineSlotPolicy.slotStart(for: now, windowSeconds: 18_000)
        )

        let weekly = await store.points(accountId: "acct-1", bucketId: "weekly")
        XCTAssertEqual(weekly.count, 1)
        XCTAssertEqual(
            weekly.first?.slotStart,
            UsageTimelineSlotPolicy.slotStart(for: now, windowSeconds: 604_800)
        )
        XCTAssertEqual(weekly.first?.rawWindowSeconds, 604_800)
        XCTAssertNotNil(weekly.first?.resetAt)

        let all = await store.allPoints()
        XCTAssertEqual(all.count, 3)
        XCTAssertEqual(Set(all.map(\.tool)), [.claude])
    }

    func testLastSampleInSlotWinsAndNewSlotAppends() async {
        let store = UsageForecastTimelineStore(fileURL: tempURL)
        let base = Date(timeIntervalSince1970: 1_780_000_000)
        await store.observe(
            [observation(bucketId: "weekly", projected: 40)],
            accountId: "acct-1",
            tool: .codex,
            now: base
        )
        await store.observe(
            [observation(bucketId: "weekly", projected: 52)],
            accountId: "acct-1",
            tool: .codex,
            now: base.addingTimeInterval(600)
        )
        await store.observe(
            [observation(bucketId: "weekly", projected: 63)],
            accountId: "acct-1",
            tool: .codex,
            now: base.addingTimeInterval(4_000)
        )

        let points = await store.points(accountId: "acct-1", bucketId: "weekly")
        XCTAssertEqual(points.count, 2)
        XCTAssertEqual(points[0].projectedUsedPercent, 52)
        XCTAssertEqual(points[0].sampledAt, base.addingTimeInterval(600))
        XCTAssertEqual(points[1].projectedUsedPercent, 63)
        XCTAssertLessThan(points[0].slotStart, points[1].slotStart)
    }

    func testMiscProvidersAreDropped() async {
        let store = UsageForecastTimelineStore(fileURL: tempURL)
        await store.observe(
            [observation(bucketId: "weekly", projected: 90)],
            accountId: "acct-1",
            tool: .zai
        )
        let points = await store.allPoints()
        XCTAssertTrue(points.isEmpty)
    }

    func testEveryDedicatedCardProviderIsRecordedAndNoMiscProviderIs() async {
        let store = UsageForecastTimelineStore(fileURL: tempURL)
        for tool in ToolType.dedicatedCardProviders {
            let account = "card-" + tool.rawValue
            await store.observe([observation(bucketId: "weekly", projected: 60)], accountId: account, tool: tool)
            let points = await store.points(accountId: account, bucketId: "weekly")
            XCTAssertEqual(points.count, 1, "\(tool) has a dedicated card, so its forecasts belong in the timeline")
        }
        for tool in ToolType.miscPageProviders {
            let account = "misc-" + tool.rawValue
            await store.observe([observation(bucketId: "weekly", projected: 60)], accountId: account, tool: tool)
            let points = await store.points(accountId: account, bucketId: "weekly")
            XCTAssertTrue(points.isEmpty, "\(tool) is a Misc provider and stays out")
        }
    }

    func testRetiredChatForecastsAreNotRecorded() async {
        let store = UsageForecastTimelineStore(fileURL: tempURL)
        await store.observe([observation(bucketId: "deep_research", projected: 40, windowSeconds: 30 * 86_400)],
                            accountId: "acct-1", tool: .chatgptChat)
        let points = await store.points(accountId: "acct-1", bucketId: "deep_research")
        XCTAssertTrue(points.isEmpty)
    }

    func testNonFiniteProjectionsAreDropped() async {
        let store = UsageForecastTimelineStore(fileURL: tempURL)
        await store.observe(
            [observation(bucketId: "weekly", projected: .nan)],
            accountId: "acct-1",
            tool: .claude
        )
        let points = await store.allPoints()
        XCTAssertTrue(points.isEmpty)
    }

    func testPruneRespectsHorizon() async {
        let store = UsageForecastTimelineStore(fileURL: tempURL)
        let old = Date(timeIntervalSince1970: 1_780_000_000)
        await store.observe(
            [observation(bucketId: "weekly", projected: 20)],
            accountId: "acct-1",
            tool: .claude,
            now: old
        )
        // Weekly forecasts retain sixteen weeks; 120 days is past that.
        await store.observe(
            [observation(bucketId: "weekly", projected: 33)],
            accountId: "acct-1",
            tool: .claude,
            now: old.addingTimeInterval(120 * 86_400)
        )
        let points = await store.points(accountId: "acct-1", bucketId: "weekly")
        XCTAssertEqual(points.count, 1)
        XCTAssertEqual(points.first?.projectedUsedPercent, 33)
    }

    func testFiniteRetentionSettingShortensHorizon() async {
        let store = UsageForecastTimelineStore(fileURL: tempURL)
        let old = Date(timeIntervalSince1970: 1_780_000_000)
        await store.observe(
            [observation(bucketId: "weekly", projected: 20)],
            accountId: "acct-1",
            tool: .claude,
            now: old,
            retentionDays: 30
        )
        await store.observe(
            [observation(bucketId: "weekly", projected: 33)],
            accountId: "acct-1",
            tool: .claude,
            now: old.addingTimeInterval(45 * 86_400),
            retentionDays: 30
        )
        let points = await store.points(accountId: "acct-1", bucketId: "weekly")
        XCTAssertEqual(points.count, 1)
        XCTAssertEqual(points.first?.projectedUsedPercent, 33)
    }

    func testPersistenceRoundTrip() async {
        let writeStore = UsageForecastTimelineStore(fileURL: tempURL)
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let reset = now.addingTimeInterval(86_400)
        await writeStore.observe(
            [
                observation(
                    bucketId: "weekly",
                    projected: 58,
                    lower: 47,
                    upper: 72,
                    resetAt: reset
                )
            ],
            accountId: "acct-1",
            tool: .gemini,
            now: now
        )
        await writeStore.flushPendingWrites()

        let readStore = UsageForecastTimelineStore(fileURL: tempURL)
        let points = await readStore.points(accountId: "acct-1", bucketId: "weekly")
        XCTAssertEqual(points.count, 1)
        let point = points.first
        XCTAssertEqual(point?.tool, .gemini)
        XCTAssertEqual(point?.projectedUsedPercent, 58)
        XCTAssertEqual(point?.projectedUsedLowerPercent, 47)
        XCTAssertEqual(point?.projectedUsedUpperPercent, 72)
        XCTAssertEqual(point?.resetAt, reset)
        XCTAssertEqual(point?.sampledAt, now)
    }

    func testFileIsWrittenOwnerOnly() async throws {
        let store = UsageForecastTimelineStore(fileURL: tempURL)
        await store.observe(
            [observation(bucketId: "weekly", projected: 10)],
            accountId: "acct-1",
            tool: .claude
        )
        await store.flushPendingWrites()

        let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.int16Value, 0o600)
    }

    func testNonDatabaseFilesAreQuarantinedBeforeRebuildAndBounded() async throws {
        let quarantine = LastGoodStateFile(url: tempURL, maxBytes: .max)
        let directory = tempURL.deletingLastPathComponent()
        let store = UsageForecastTimelineStore(fileURL: tempURL)
        let originals = (0..<5).map { Data("not a database \($0)".utf8) }
        for original in originals {
            await store.close()
            try original.write(to: tempURL, options: .atomic)
            let initial = await store.allPoints()
            XCTAssertTrue(initial.isEmpty)

            await store.observe(
                [observation(bucketId: "weekly", projected: 30)],
                accountId: "acct-1",
                tool: .claude
            )
            let points = await store.allPoints()
            XCTAssertEqual(points.count, 1)
        }
        let parked = try quarantine.quarantinedNames().map {
            try Data(contentsOf: directory.appendingPathComponent($0).appendingPathComponent(tempURL.lastPathComponent))
        }
        XCTAssertEqual(parked, Array(originals.suffix(LastGoodStateFile.retainedQuarantineCount)))
        await store.eraseAll()
        XCTAssertTrue(quarantine.quarantinedNames().isEmpty)
    }

    func testCorruptSQLiteDatabaseIsQuarantinedBeforeRebuild() async throws {
        let fixture = try XCTUnwrap(TimelineSQLite(url: tempURL))
        XCTAssertTrue(fixture.exec("CREATE TABLE fixture (value TEXT)"))
        fixture.close()
        var original = try Data(contentsOf: tempURL)
        // Damage the first page's b-tree header, leaving the SQLite signature intact.
        original[100] = 0
        try original.write(to: tempURL)

        let probe = try XCTUnwrap(TimelineSQLite(url: tempURL, readOnly: true))
        // Reading user_version only needs the header. Query the damaged page.
        XCTAssertFalse(probe.exec("SELECT name FROM sqlite_schema"))
        XCTAssertEqual(sqlite3_errcode(probe.handle), SQLITE_CORRUPT)
        probe.close()

        let store = UsageForecastTimelineStore(fileURL: tempURL)
        await store.observe([observation(bucketId: "weekly", projected: 30)], accountId: "acct", tool: .claude)
        let points = await store.allPoints()
        XCTAssertEqual(points.count, 1)
        let quarantine = LastGoodStateFile(url: tempURL, maxBytes: .max)
        let parked = try XCTUnwrap(quarantine.quarantinedNames().first)
        let parkedURL = tempURL.deletingLastPathComponent().appendingPathComponent(parked)
            .appendingPathComponent(tempURL.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: parkedURL), original)
        await store.close()
    }

    func testSchemaCreationFailureQuarantinesDatabaseBeforeRebuild() async throws {
        let fixture = try XCTUnwrap(TimelineSQLite(url: tempURL))
        XCTAssertTrue(fixture.exec("""
            CREATE TABLE fixture (value TEXT);
            CREATE INDEX forecast_points ON fixture(value);
            """))
        fixture.close()
        let original = try Data(contentsOf: tempURL)

        let store = UsageForecastTimelineStore(fileURL: tempURL)
        await store.observe([observation(bucketId: "weekly", projected: 30)], accountId: "acct", tool: .claude)
        let points = await store.allPoints()
        XCTAssertEqual(points.count, 1)
        let quarantine = LastGoodStateFile(url: tempURL, maxBytes: .max)
        let parked = try XCTUnwrap(quarantine.quarantinedNames().first)
        let parkedURL = tempURL.deletingLastPathComponent().appendingPathComponent(parked)
            .appendingPathComponent(tempURL.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: parkedURL), original)
        await store.close()
    }

    func testTransientSchemaErrorsPreserveHistoryAndRetryOnReopen() async throws {
        let seed = UsageForecastTimelineStore(fileURL: tempURL)
        await seed.observe([observation(bucketId: "weekly", projected: 30)], accountId: "acct", tool: .claude)
        let originalPoints = await seed.allPoints()
        XCTAssertEqual(originalPoints.count, 1)
        await seed.close()
        let originalBytes = try Data(contentsOf: tempURL)

        for code in [SQLITE_IOERR, SQLITE_FULL, SQLITE_ERROR] {
            let failing = UsageForecastTimelineStore(fileURL: tempURL) { _, _ in code }
            let disabled = await failing.allPoints()
            XCTAssertTrue(disabled.isEmpty, "SQLite code \(code)")
            await failing.observe([observation(bucketId: "weekly", projected: 90)],
                                  accountId: "acct", tool: .claude)
            await failing.close()
            XCTAssertEqual(try Data(contentsOf: tempURL), originalBytes, "SQLite code \(code)")
            XCTAssertTrue(LastGoodStateFile(url: tempURL, maxBytes: .max).quarantinedNames().isEmpty)
        }

        let reopened = UsageForecastTimelineStore(fileURL: tempURL)
        let recovered = await reopened.allPoints()
        XCTAssertEqual(recovered, originalPoints)
        await reopened.close()
    }

    func testOversizedFileIsIgnored() async throws {
        // Garbage past the defensive cap at the database path is corrupt, not
        // history: the store must recover to a small fresh database and keep
        // working afterwards.
        try Data(count: 25 * 1024 * 1024).write(to: tempURL, options: .atomic)
        let store = UsageForecastTimelineStore(fileURL: tempURL)
        let initial = await store.allPoints()
        XCTAssertTrue(initial.isEmpty)

        await store.observe(
            [observation(bucketId: "weekly", projected: 12)],
            accountId: "acct-1",
            tool: .claude
        )
        await store.flushPendingWrites()

        let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? .max
        XCTAssertLessThan(size, 64 * 1_024)
    }

    func testOversizedLegacyJSONIsNotImported() async throws {
        let legacyURL = tempURL.deletingPathExtension().appendingPathExtension("legacy.json")
        let original = Data(count: 25 * 1024 * 1024)
        try original.write(to: legacyURL, options: .atomic)

        let store = UsageForecastTimelineStore(fileURL: tempURL, legacyJSONURL: legacyURL)
        let points = await store.allPoints()
        XCTAssertTrue(points.isEmpty)
        XCTAssertTrue(try Data(contentsOf: legacyURL) == original)
        await store.close()
    }

    func testLegacyJSONImportsAndIsRemoved() async throws {
        let sampledAt = Date(timeIntervalSince1970: 1_780_000_000)
        let point = ForecastTimelinePoint(
            accountId: "acct-legacy",
            tool: .codex,
            bucketId: "weekly",
            slotStart: sampledAt,
            sampledAt: sampledAt,
            projectedUsedPercent: 61,
            projectedUsedLowerPercent: 50,
            projectedUsedUpperPercent: 74
        )
        struct LegacyStorage: Encodable {
            let schemaVersion = 1
            let points: [ForecastTimelinePoint]
        }
        let legacyURL = tempURL.deletingPathExtension().appendingPathExtension("legacy.json")
        try JSONEncoder().encode(LegacyStorage(points: [point])).write(to: legacyURL, options: .atomic)

        let store = UsageForecastTimelineStore(fileURL: tempURL, legacyJSONURL: legacyURL)
        let migrated = await store.points(accountId: "acct-legacy", bucketId: "weekly")
        XCTAssertEqual(migrated.count, 1)
        XCTAssertEqual(migrated.first?.projectedUsedPercent, 61)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
    }

    func testFutureSchemaLegacyJSONIsPreserved() async throws {
        struct FutureStorage: Encodable {
            let schemaVersion = 99
            let points: [ForecastTimelinePoint]
        }
        let sampledAt = Date(timeIntervalSince1970: 1_780_000_000)
        let point = ForecastTimelinePoint(
            accountId: "acct-future",
            tool: .codex,
            bucketId: "weekly",
            slotStart: sampledAt,
            sampledAt: sampledAt,
            projectedUsedPercent: 61,
            projectedUsedLowerPercent: 50,
            projectedUsedUpperPercent: 74
        )
        let legacyURL = tempURL.deletingPathExtension().appendingPathExtension("legacy.json")
        let original = try JSONEncoder().encode(FutureStorage(points: [point]))
        try original.write(to: legacyURL, options: .atomic)

        let store = UsageForecastTimelineStore(fileURL: tempURL, legacyJSONURL: legacyURL)
        let points = await store.allPoints()
        XCTAssertTrue(points.isEmpty)
        XCTAssertEqual(try Data(contentsOf: legacyURL), original)
        await store.close()
    }

    func testMalformedLegacyJSONIsPreserved() async throws {
        let legacyURL = tempURL.deletingLastPathComponent().appendingPathComponent("forecast_timeline.json")
        let original = Data(#"{"schemaVersion":1,"points":["#.utf8)
        try original.write(to: legacyURL)

        let store = UsageForecastTimelineStore(fileURL: tempURL, legacyJSONURL: legacyURL)
        let points = await store.allPoints()
        XCTAssertTrue(points.isEmpty)
        XCTAssertEqual(try Data(contentsOf: legacyURL), original)
        await store.close()
    }

    func testFailedLegacyImportRollsBackAndRetryKeepsNewerLivePoint() async throws {
        let legacyURL = tempURL.deletingLastPathComponent().appendingPathComponent("forecast_timeline.json")
        let seed = UsageForecastTimelineStore(fileURL: tempURL)
        _ = await seed.allPoints()
        await seed.close()
        let fixture = try XCTUnwrap(TimelineSQLite(url: tempURL))
        XCTAssertTrue(fixture.exec("""
            CREATE TRIGGER reject_second_point BEFORE INSERT ON forecast_points
            WHEN NEW.bucket_id = 'second'
            BEGIN SELECT RAISE(ABORT, 'synthetic import failure'); END;
            """))
        fixture.close()

        struct LegacyStorage: Encodable {
            let schemaVersion = 1
            let points: [ForecastTimelinePoint]
        }
        let sampledAt = UsageTimelineSlotPolicy.slotStart(
            for: Date(timeIntervalSince1970: 1_780_000_000), windowSeconds: 604_800
        )
        let points = ["first", "second"].map { bucketId in
            ForecastTimelinePoint(
                accountId: "acct-legacy", tool: .codex, bucketId: bucketId,
                slotStart: sampledAt, sampledAt: sampledAt, projectedUsedPercent: 61,
                projectedUsedLowerPercent: 50, projectedUsedUpperPercent: 74
            )
        }
        let original = try JSONEncoder().encode(LegacyStorage(points: points))
        try original.write(to: legacyURL)

        let failing = UsageForecastTimelineStore(fileURL: tempURL, legacyJSONURL: legacyURL)
        let partial = await failing.allPoints()
        XCTAssertTrue(partial.isEmpty)
        XCTAssertEqual(try Data(contentsOf: legacyURL), original)
        await failing.observe([observation(bucketId: "first", projected: 80)], accountId: "acct-legacy",
                              tool: .codex, now: sampledAt.addingTimeInterval(60))
        let livePoints = await failing.allPoints()
        let live = try XCTUnwrap(livePoints.first)
        XCTAssertEqual(live.slotStart, sampledAt)
        await failing.close()

        let repair = try XCTUnwrap(TimelineSQLite(url: tempURL))
        XCTAssertTrue(repair.exec("DROP TRIGGER reject_second_point"))
        repair.close()
        let retry = UsageForecastTimelineStore(fileURL: tempURL, legacyJSONURL: legacyURL)
        let imported = await retry.allPoints()
        XCTAssertEqual(Set(imported), Set([live, points[1]]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
        await retry.close()

        let reopened = UsageForecastTimelineStore(fileURL: tempURL)
        let committed = await reopened.allPoints()
        XCTAssertEqual(Set(committed), Set([live, points[1]]))
        await reopened.close()
    }

    func testNewerSQLiteSchemaDisablesReadsAndWritesWithoutReplacingFile() async throws {
        let fixture = try XCTUnwrap(TimelineSQLite(url: tempURL))
        XCTAssertTrue(fixture.exec("""
            PRAGMA user_version = 99;
            CREATE TABLE future_points (value TEXT NOT NULL);
            INSERT INTO future_points VALUES ('synthetic marker');
            """))
        fixture.close()
        let original = try Data(contentsOf: tempURL)

        let store = UsageForecastTimelineStore(fileURL: tempURL)
        let initial = await store.allPoints()
        XCTAssertTrue(initial.isEmpty)
        await store.observe([observation(bucketId: "weekly", projected: 30)], accountId: "acct", tool: .claude)
        await store.flushPendingWrites()
        await store.close()

        XCTAssertEqual(try Data(contentsOf: tempURL), original)
        let readback = try XCTUnwrap(TimelineSQLite(url: tempURL, readOnly: true))
        defer { readback.close() }
        XCTAssertEqual(readback.userVersion, 99)
    }

    func testHotRollbackJournalRecoversCommittedForecastHistory() async throws {
        let seed = UsageForecastTimelineStore(fileURL: tempURL)
        await seed.observe([observation(bucketId: "weekly", projected: 30)], accountId: "acct", tool: .claude)
        let committed = await seed.allPoints()
        XCTAssertEqual(committed.count, 1)
        await seed.close()

        let journalURL = try leaveHotRollbackJournal(
            changes: "UPDATE forecast_points SET projected_used_percent = 90; PRAGMA user_version = 99"
        )
        let store = UsageForecastTimelineStore(fileURL: tempURL)
        let recovered = await store.allPoints()
        XCTAssertEqual(recovered, committed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
        await store.close()
    }

    func testHotRollbackJournalPreservesNewerCommittedSchema() async throws {
        let fixture = try XCTUnwrap(TimelineSQLite(url: tempURL))
        XCTAssertTrue(fixture.exec("""
            PRAGMA user_version = 99;
            CREATE TABLE future_points (value TEXT NOT NULL);
            INSERT INTO future_points VALUES ('synthetic marker');
            """))
        fixture.close()
        let original = try Data(contentsOf: tempURL)

        let journalURL = try leaveHotRollbackJournal(
            changes: "UPDATE future_points SET value = 'uncommitted marker'; PRAGMA user_version = 1"
        )
        let store = UsageForecastTimelineStore(fileURL: tempURL)
        let disabled = await store.allPoints()
        XCTAssertTrue(disabled.isEmpty)
        await store.observe([observation(bucketId: "weekly", projected: 30)], accountId: "acct", tool: .claude)
        await store.close()

        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
        XCTAssertEqual(try Data(contentsOf: tempURL), original)
        XCTAssertTrue(LastGoodStateFile(url: tempURL, maxBytes: .max).quarantinedNames().isEmpty)
        let readback = try XCTUnwrap(TimelineSQLite(url: tempURL, readOnly: true))
        defer { readback.close() }
        XCTAssertEqual(readback.readUserVersion(), 99)
    }

    func testHotRollbackJournalRecoversCommittedResetReading() throws {
        let history = tempURL.deletingLastPathComponent().appendingPathComponent("history.json")
        let journal = ResetReadingJournal(history: history)
        tempURL = journal.url
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let row = ResetReading(id: UUID(), account: "synthetic", tool: .claude, bucket: "5h",
                               at: time, queried: time, used: 40, deadline: time.addingTimeInterval(18000),
                               seconds: 18000, notStarted: false, rolling: false)
        journal.append([row])
        journal.closeDatabase()
        let rollback = try leaveHotRollbackJournal(changes: "DELETE FROM readings")
        let recovered = ResetReadingJournal(history: history)
        recovered.load()
        XCTAssertTrue(recovered.isReadable)
        XCTAssertEqual(recovered.rows[row.key], [row])
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollback.path))
    }

    private func leaveHotRollbackJournal(changes: String) throws -> URL {
        let journalURL = URL(fileURLWithPath: tempURL.path + "-journal")
        let (mainBytes, journalBytes) = try captureUncommittedDatabase(journalURL: journalURL, changes: changes)
        // Restore both snapshots after closing the writer to model a crash
        // after dirty pages reached disk and before the transaction committed.
        try mainBytes.write(to: tempURL)
        try journalBytes.write(to: journalURL)
        let readOnly = try XCTUnwrap(TimelineSQLite(url: tempURL, readOnly: true))
        defer { readOnly.close() }
        XCTAssertNil(readOnly.readUserVersion())
        XCTAssertEqual(sqlite3_extended_errcode(readOnly.handle), SQLITE_READONLY | (3 << 8))
        return journalURL
    }

    private func captureUncommittedDatabase(journalURL: URL, changes: String) throws -> (Data, Data) {
        let writer = try XCTUnwrap(TimelineSQLite(url: tempURL))
        defer { writer.close() }
        XCTAssertTrue(writer.exec("PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL"))
        let committed = try Data(contentsOf: tempURL)
        XCTAssertTrue(writer.exec("BEGIN IMMEDIATE"))
        XCTAssertTrue(writer.exec(changes))
        XCTAssertEqual(sqlite3_db_cacheflush(writer.handle), SQLITE_OK)
        let uncommitted = try Data(contentsOf: tempURL)
        XCTAssertNotEqual(uncommitted, committed)
        return (uncommitted, try Data(contentsOf: journalURL))
    }

    func testNewerSQLiteSchemaInUncheckpointedWALPreservesBothFiles() async throws {
        let seedURL = tempURL.deletingLastPathComponent().appendingPathComponent("future-seed.sqlite3")
        let seedWAL = URL(fileURLWithPath: seedURL.path + "-wal")
        let (mainBytes, walBytes): (Data, Data) = try {
            let fixture = try XCTUnwrap(TimelineSQLite(url: seedURL))
            defer { fixture.close() }
            XCTAssertTrue(fixture.exec("""
                PRAGMA journal_mode=WAL;
                PRAGMA wal_autocheckpoint=0;
                PRAGMA user_version=99;
                CREATE TABLE future_points (value TEXT NOT NULL);
                INSERT INTO future_points VALUES ('synthetic WAL marker');
                """))
            XCTAssertEqual(fixture.userVersion, 99)
            return (try Data(contentsOf: seedURL), try Data(contentsOf: seedWAL))
        }()
        XCTAssertGreaterThan(walBytes.count, 32)
        XCTAssertEqual(Array(mainBytes[60..<64]), [0, 0, 0, 0], "version 99 exists only in the WAL")

        // Closing a WAL writer can checkpoint. Stage the committed bytes
        // captured before close, with no connection to the store's fixture.
        let walURL = URL(fileURLWithPath: tempURL.path + "-wal")
        try mainBytes.write(to: tempURL)
        try walBytes.write(to: walURL)

        let store = UsageForecastTimelineStore(fileURL: tempURL)
        let initial = await store.allPoints()
        XCTAssertTrue(initial.isEmpty)
        await store.observe([observation(bucketId: "weekly", projected: 30)], accountId: "acct", tool: .claude)
        await store.flushPendingWrites()
        await store.close()

        XCTAssertEqual(try Data(contentsOf: tempURL), mainBytes)
        XCTAssertEqual(try Data(contentsOf: walURL), walBytes)
    }

    func testObservationMirrorsComputedForecast() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(3 * 86_400)
        let bucket = QuotaBucket(
            id: "weekly",
            title: "Weekly",
            shortLabel: "Weekly",
            usedPercent: 42,
            resetAt: reset,
            rawWindowSeconds: 7 * 86_400
        )
        let forecast = try XCTUnwrap(QuotaPaceForecast.compute(
            bucket: bucket,
            observations: [],
            cycles: [],
            now: now
        ))
        let observation = BucketForecastObservation(bucket: bucket, forecast: forecast)
        XCTAssertEqual(observation.bucketId, "weekly")
        XCTAssertEqual(observation.resetAt, reset)
        XCTAssertEqual(observation.rawWindowSeconds, 7 * 86_400)
        XCTAssertEqual(observation.projectedUsedPercent, forecast.projectedUsedPercent)
        XCTAssertEqual(observation.projectedUsedLowerPercent, forecast.projectedUsedLowerPercent)
        XCTAssertEqual(observation.projectedUsedUpperPercent, forecast.projectedUsedUpperPercent)
    }
}
