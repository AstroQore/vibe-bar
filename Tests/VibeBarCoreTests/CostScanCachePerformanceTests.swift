import SQLite3
import VibeBarLocalKit
import XCTest
@testable import VibeBarCore

final class CostScanCachePerformanceTests: XCTestCase {
    private func makeTempHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarScanCacheTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    private func event(_ date: Date) -> CostUsageScanCache.ParsedEvent {
        CostUsageScanCache.ParsedEvent(
            date: date,
            model: "gpt-5",
            input: 100,
            output: 20,
            cache: 0
        )
    }

    func testMigratesALegacyCacheWithAnEntryLargerThan128MiB() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        // Padding a cached model name is the cheapest way to get a genuinely
        // oversized file without synthesising millions of events.
        let padded = String(repeating: "m", count: 129 * 1024 * 1024)
        var cache = CostUsageScanCache()
        cache.store(
            [CostUsageScanCache.ParsedEvent(
                date: Date(timeIntervalSince1970: 1_700_000_000),
                model: padded,
                input: 1,
                output: 1,
                cache: 0
            )],
            for: "/Users/example/.codex/sessions/a.jsonl",
            mtime: Date(timeIntervalSince1970: 1_700_000_000),
            size: 10
        )
        let url = CostUsageScanCache.legacyFileURL(homeDirectory: home.path, tool: .codex)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(cache).write(to: url)
        let size = try XCTUnwrap(
            (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        )
        XCTAssertGreaterThan(size, 128 * 1024 * 1024)

        let loaded = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        XCTAssertEqual(loaded.entries.count, 1, "an oversized cache must still be reused")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    private func writeLegacy(_ cache: CostUsageScanCache, home: URL) throws -> URL {
        let url = CostUsageScanCache.legacyFileURL(homeDirectory: home.path, tool: .codex)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(cache).write(to: url)
        return url
    }

    func testTransientLegacyReadFailureRetriesWithoutCommittingHeader() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let date = Date(timeIntervalSince1970: 1_762_339_200)
        let path = home.appendingPathComponent("rotated.jsonl").path
        var legacy = CostUsageScanCache()
        legacy.store([event(date)], for: path, mtime: date, size: 42)
        let url = CostUsageScanCache.legacyFileURL(homeDirectory: home.path, tool: .codex)
        // A path that cannot be read as a file is neither missing nor malformed JSON.
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var deferred = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        deferred.store([event(date)], for: "live.jsonl", mtime: date, size: 1)
        deferred.saveIfDirty(homeDirectory: home.path, tool: .codex)
        let databaseURL = CostUsageScanCache.fileURL(homeDirectory: home.path, tool: .codex)
        XCTAssertNil(CostUsageScanCacheDatabase(url: databaseURL)?.readHeader())

        try FileManager.default.removeItem(at: url)
        _ = try writeLegacy(legacy, home: home)
        var retried = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        XCTAssertEqual(retried.reusable(for: path, mtime: date, size: 42)?.count, 1)
        retried.prune(known: [])
        retried.saveIfDirty(homeDirectory: home.path, tool: .codex)
        let reopened = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        XCTAssertNil(reopened.lastKnownEvents(for: path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testNarrowerRetentionImportsAndRemovesLegacyCache() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date()
        let path = home.appendingPathComponent("rotated.jsonl").path
        var legacy = CostUsageScanCache(retentionDays: 30)
        legacy.store([event(now.addingTimeInterval(-14 * 86_400)), event(now)],
                     for: path, mtime: now, size: 42)
        let url = try writeLegacy(legacy, home: home)

        var migrated = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex, retentionDays: 7)
        XCTAssertEqual(migrated.retentionDays, 7)
        XCTAssertEqual(migrated.reusable(for: path, mtime: now, size: 42)?.map(\.date), [now])
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testInvalidLegacyEntryDoesNotDiscardOtherEntries() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let date = Date(timeIntervalSince1970: 1_762_339_200)
        var legacy = CostUsageScanCache()
        legacy.store([event(date)], for: "rotated.jsonl", mtime: date, size: 42)
        let url = try writeLegacy(legacy, home: home)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var entries = try XCTUnwrap(json["entries"] as? [String: Any])
        let sessions = home.appendingPathComponent(".codex/sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let live = sessions.appendingPathComponent("live.jsonl")
        entries[live.path] = ["events": "bad"]
        json["entries"] = entries
        try JSONSerialization.data(withJSONObject: json).write(to: url)

        var migrated = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        XCTAssertEqual(migrated.reusable(for: "rotated.jsonl", mtime: date, size: 42)?.count, 1)
        XCTAssertNil(migrated.lastKnownEvents(for: live.path))
        let backup = try XCTUnwrap(LastGoodStateFile(url: url, maxBytes: .max).quarantinedNames().last)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent(backup).path))

        let log = #"{"timestamp":"2025-11-05T06:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000,"output_tokens":100}}}}"#
        try log.write(to: live, atomically: true, encoding: .utf8)
        let scanned = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: date)
        XCTAssertEqual(scanned?.allTimeRequests, 1)
    }

    func testUndecodableSQLiteHeaderIsPreservedAndRebuilt() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let date = Date(timeIntervalSince1970: 1_762_339_200)
        CostUsageScanCache().save(homeDirectory: home.path, tool: .codex)
        let url = CostUsageScanCache.fileURL(homeDirectory: home.path, tool: .codex)
        var pointer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &pointer), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(pointer, "UPDATE scan_header SET payload = x'7b'", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(pointer), SQLITE_OK)
        let damaged = try Data(contentsOf: url)

        var cache = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        cache.store([event(date)], for: "live.jsonl", mtime: date, size: 42)
        cache.saveIfDirty(homeDirectory: home.path, tool: .codex)

        var reloaded = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        XCTAssertEqual(reloaded.reusable(for: "live.jsonl", mtime: date, size: 42)?.count, 1)
        let backup = try XCTUnwrap(LastGoodStateFile(url: url, maxBytes: .max).quarantinedNames().last)
        XCTAssertEqual(try Data(contentsOf: url.deletingLastPathComponent().appendingPathComponent(backup)), damaged)
    }

    func testScratchOpenFailureDoesNotPublishUndercountedClaudeSnapshot() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(timeIntervalSince1970: 1_762_339_200)
        let project = home.appendingPathComponent(".claude/projects/example")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let line = #"{"type":"assistant","timestamp":"2025-11-05T06:00:00.000Z","sessionId":"s1","requestId":"r1","message":{"id":"m1","model":"claude-sonnet-4-5","usage":{"input_tokens":1000,"output_tokens":100}}}"#
        try line.write(to: project.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8)
        let ledger = try UsageEventLedger(url: home.appendingPathComponent("ledger.sqlite3"))
        let filter = UsageLedgerFixtures.wideFilter(around: now)
        let baseline = await CostUsageScanner.scan(tool: .claude, homeDirectory: home.path, now: now, eventSink: ledger)
        let before = try XCTUnwrap(baseline)
        XCTAssertEqual(before.allTimeRequests, 1)
        XCTAssertGreaterThan(before.allTimeCostUSD, 0)
        let usageBefore = try await ledger.summary(filter)
        let failed = await CostUsageScanScratch.$openDatabase.withValue({ nil }) {
            await CostUsageScanner.scan(tool: .claude, homeDirectory: home.path, now: now, eventSink: ledger)
        }
        XCTAssertEqual(failed ?? before, before)
        let usageAfter = try await ledger.summary(filter)
        XCTAssertEqual(usageAfter.requests, usageBefore.requests)
        XCTAssertEqual(usageAfter.realTotalTokens, usageBefore.realTotalTokens)
        XCTAssertEqual(usageAfter.costMicros, usageBefore.costMicros)
    }

    func testScratchWriteFailureRejectsPartialCodexSnapshot() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(timeIntervalSince1970: 1_762_339_200)
        let sessions = home.appendingPathComponent(".codex/sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        func record(_ id: String) -> String {
            #"{"timestamp":"2025-11-05T06:00:00.000Z","type":"token_usage_record","payload":{"response_id":"\#(id)","usage":{"input_tokens":1000,"output_tokens":100}}}"#
        }
        let lines = [record("normal"), record(String(repeating: "r", count: 2048))]
        try lines.joined(separator: "\n").write(to: sessions.appendingPathComponent("session.jsonl"),
                                                   atomically: true, encoding: .utf8)
        let ledger = try UsageEventLedger(url: home.appendingPathComponent("ledger.sqlite3"))
        let filter = UsageLedgerFixtures.wideFilter(around: now)
        let baseline = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
        let before = try XCTUnwrap(baseline)
        XCTAssertEqual(before.allTimeRequests, 2)
        XCTAssertGreaterThan(before.allTimeCostUSD, 0)
        let usageBefore = try await ledger.summary(filter)
        let failed = await CostUsageScanScratch.$openDatabase.withValue({
            guard let database = TimelineSQLite(path: ":memory:") else { return nil }
            // Let the first identity write succeed and reject the later oversized bind.
            sqlite3_limit(database.handle, SQLITE_LIMIT_LENGTH, 1024)
            return database
        }) {
            await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
        }
        XCTAssertNil(failed)
        let usageAfter = try await ledger.summary(filter)
        XCTAssertEqual(usageAfter.requests, usageBefore.requests)
        XCTAssertEqual(usageAfter.realTotalTokens, usageBefore.realTotalTokens)
        XCTAssertEqual(usageAfter.costMicros, usageBefore.costMicros)
    }

    func testCodexArchiveReusesRolloutCacheIdentity() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date()
        let active = home.appendingPathComponent(".codex/sessions/2026/11/05")
        let archive = home.appendingPathComponent(".codex/archived_sessions")
        let file = active.appendingPathComponent("rollout-2026-11-05T06-00-00-00000000-0000-4000-8000-000000000001.jsonl")
        for directory in [active, archive] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60))
        let log = #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"token_count","model":"gpt-5","info":{"last_token_usage":{"input_tokens":1000}}}}"#
        try log.write(to: file, atomically: true, encoding: .utf8)
        let initial = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now)
        let originalKeys = Set(CostUsageScanCache.load(homeDirectory: home.path, tool: .codex).entries.keys)
        XCTAssertEqual(initial?.allTimeTokens, 1000)
        XCTAssertEqual(originalKeys.count, 1)

        try FileManager.default.moveItem(at: file, to: archive.appendingPathComponent(file.lastPathComponent))
        let archived = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now)
        let cache = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        XCTAssertEqual(archived, initial)
        XCTAssertEqual(Set(cache.entries.keys), originalKeys)
        XCTAssertTrue(cache.allowsHistoryReplacement)
    }

    func testCompleteScanAfterDeletingMigratedRollout() async throws {
        try await assertCompleteAfterMovingMigratedRollout(archive: false)
    }

    func testCompleteScanAfterArchivingMigratedRollout() async throws {
        try await assertCompleteAfterMovingMigratedRollout(archive: true)
    }

    private func assertCompleteAfterMovingMigratedRollout(archive: Bool) async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(timeIntervalSince1970: 1_762_339_200)
        let sessions = home.appendingPathComponent(".codex/sessions")
        let file = sessions.appendingPathComponent("session.jsonl")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let log = #"{"timestamp":"2025-11-05T06:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000,"output_tokens":100}}}}"#
        try log.write(to: file, atomically: true, encoding: .utf8)
        _ = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, retentionDays: 0)
        let sqlite = CostUsageScanCache.fileURL(homeDirectory: home.path, tool: .codex)
        let legacy = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex, retentionDays: 0)
        let oldKey = try XCTUnwrap(legacy.entries.keys.first)
        _ = try writeLegacy(legacy, home: home)
        try FileManager.default.removeItem(at: sqlite)

        let migrated = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, retentionDays: 0)
        XCTAssertEqual(migrated?.scanCoverage?.isComplete, false)
        XCTAssertEqual(migrated?.scanCoverage?.liveSourcesComplete, true)
        if archive {
            let archived = home.appendingPathComponent(".codex/archived_sessions")
            try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: file, to: archived.appendingPathComponent(file.lastPathComponent))
        } else {
            try FileManager.default.removeItem(at: file)
        }

        for _ in 0..<2 {
            let ledger = try UsageEventLedger(url: home.appendingPathComponent("ledger.sqlite3"))
            let next = await CostUsageScanner.scan(
                tool: .codex, homeDirectory: home.path, now: now, retentionDays: 0, eventSink: ledger
            )
            XCTAssertEqual(next?.scanCoverage?.isComplete, false)
            let complete = await ledger.quotaCapacityScanIsComplete(for: .codex)
            let ready = try await ledger.quotaCapacityReady(for: .codex)
            XCTAssertTrue(complete)
            XCTAssertTrue(ready)
            XCTAssertEqual(next?.allTimeRequests, archive ? 1 : 0)
            let reopened = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex, retentionDays: 0)
            XCTAssertEqual(reopened.entries[oldKey]?.events.count, 1)
        }
    }

    func testLossyRecoveryKeepsHistoryAndRollupPendingAcrossReopen() async throws {
        for damage in ["sqlite", "invalid-json", "skipped-entry", "missing"] {
            try await assertLossyRecoveryPreservesAccounting(damage: damage)
        }
    }

    private func assertLossyRecoveryPreservesAccounting(damage: String) async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date()
        let timestamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60))
        let sessions = home.appendingPathComponent(".codex/sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let live = sessions.appendingPathComponent("live.jsonl")
        let removed = sessions.appendingPathComponent("removed.jsonl")
        let log = #"{"timestamp":"\#(timestamp)","type":"event_msg","payload":{"type":"token_count","model":"gpt-5","info":{"last_token_usage":{"input_tokens":1000,"output_tokens":100}}}}"#
        try log.write(to: live, atomically: true, encoding: .utf8)
        try log.replacingOccurrences(of: "1000", with: "2000")
            .write(to: removed, atomically: true, encoding: .utf8)
        let ledgerFile = home.appendingPathComponent("ledger.sqlite3")
        let ledger = try UsageEventLedger(url: ledgerFile)
        let initial = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
        let before = try XCTUnwrap(initial)
        let point = try XCTUnwrap(before.dailyHistory.first)
        XCTAssertGreaterThan(point.costUSD, 0)
        XCTAssertEqual(before.allTimeRequests, 2)
        let filter = UsageLedgerFixtures.wideFilter(around: now)
        try await ledger.rollupAndPrune(now: now.addingTimeInterval(86_400), detailDays: 0, retentionDays: 30)
        let usageBefore = try await ledger.summary(filter)
        try executeCacheSQL(
            """
            INSERT INTO ledger_meta(key, value) VALUES ('rollup_rebuild_pending:codex', '1');
            DELETE FROM ingested_files WHERE tool = 'codex';
            """,
            at: ledgerFile
        )

        let historyFile = home.appendingPathComponent("cost_history.json")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let day = formatter.string(from: point.date)
        let json = #"{"schemaVersion":2,"calculationVersion":\#(CostUsagePricing.calculationVersion),"historyCorrectionVersion":7,"entries":[{"tool":"codex","date":"\#(day)","costUSD":\#(point.costUSD),"totalTokens":\#(point.totalTokens)}]}"#
        try json.write(to: historyFile, atomically: true, encoding: .utf8)

        let sqlite = CostUsageScanCache.fileURL(homeDirectory: home.path, tool: .codex)
        let legacy = CostUsageScanCache.legacyFileURL(homeDirectory: home.path, tool: .codex)
        switch damage {
        case "sqlite":
            try Data(repeating: 65, count: 4096).write(to: sqlite)
        case "invalid-json":
            try FileManager.default.removeItem(at: sqlite)
            try Data("{".utf8).write(to: legacy)
        case "skipped-entry":
            try FileManager.default.removeItem(at: sqlite)
            try Data(#"{"schemaVersion":9,"entries":{"removed.jsonl":{}}}"#.utf8).write(to: legacy)
        case "missing":
            try FileManager.default.removeItem(at: sqlite)
        default:
            break
        }
        try FileManager.default.removeItem(at: removed)
        for _ in 0..<2 {
            let reopened = try UsageEventLedger(url: ledgerFile)
            let history = CostHistoryStore(fileURL: historyFile)
            let scan = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: reopened)
            let snapshot = try XCTUnwrap(scan)
            XCTAssertEqual(snapshot.scanCoverage?.isComplete, false, damage)
            let saved = await history.mergeAndAugment(snapshot, retentionDays: 30)
            await history.flushPendingWrites()
            XCTAssertEqual(saved.allTimeTokens, before.allTimeTokens, damage)
            XCTAssertEqual(saved.allTimeCostUSD, before.allTimeCostUSD, damage)
            let pending = try await reopened.isRollupRebuildPending(.codex)
            XCTAssertTrue(pending, damage)
            let usage = try await reopened.summary(filter)
            XCTAssertGreaterThanOrEqual(usage.realTotalTokens, usageBefore.realTotalTokens, damage)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(usage.costMicros), try XCTUnwrap(usageBefore.costMicros), damage)
        }
    }

    func testHeaderRepairDoesNotReimportLeftoverLegacyJSON() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let date = Date(timeIntervalSince1970: 1_762_339_200)
        var old = CostUsageScanCache()
        old.store([event(date)], for: "same.jsonl", mtime: date, size: 42)
        let legacy = try writeLegacy(old, home: home)
        let saved = try Data(contentsOf: legacy)
        var imported = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        imported.store([], for: "same.jsonl", mtime: date, size: 99)
        imported.saveIfDirty(homeDirectory: home.path, tool: .codex)
        try saved.write(to: legacy)
        let sqlite = CostUsageScanCache.fileURL(homeDirectory: home.path, tool: .codex)
        try executeCacheSQL("UPDATE scan_header SET payload = x'7b'", at: sqlite)

        for _ in 0..<2 {
            let repaired = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
            XCTAssertEqual(repaired.lastKnownEvents(for: "same.jsonl")?.count, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        }
    }

    func testMissingHeaderDoesNotReplayLegacyAfterEveryRowWasRemoved() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let date = Date()
        var old = CostUsageScanCache()
        old.store([event(date)], for: "old.jsonl", mtime: date, size: 42)
        let legacy = try writeLegacy(old, home: home)
        let saved = try Data(contentsOf: legacy)
        let imported = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        XCTAssertEqual(imported.entries.count, 1)
        let sqlite = CostUsageScanCache.fileURL(homeDirectory: home.path, tool: .codex)
        try executeCacheSQL("DELETE FROM scan_entries; DELETE FROM scan_header", at: sqlite)
        try saved.write(to: legacy)

        let repaired = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        XCTAssertTrue(repaired.entries.isEmpty)
        XCTAssertFalse(repaired.allowsHistoryReplacement)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testDamagedLegacyDefersHistoricalReplacementAfterReopen() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let legacy = CostUsageScanCache.legacyFileURL(homeDirectory: home.path, tool: .codex)
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: legacy)
        let first = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, retentionDays: 0)
        XCTAssertEqual(first?.scanCoverage?.isComplete, false)
        let reopened = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, retentionDays: 0)
        XCTAssertEqual(reopened?.scanCoverage?.isComplete, false)
        XCTAssertEqual(reopened?.scanCoverage?.liveSourcesComplete, true)
    }

    func testPruneRemovesEmptyRecoveredEntryWithUnlimitedRetention() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        var initial = CostUsageScanCache(retentionDays: 0)
        initial.store([], for: "missing.jsonl", mtime: Date(), size: 42)
        initial.save(homeDirectory: home.path, tool: .codex)
        let sqlite = CostUsageScanCache.fileURL(homeDirectory: home.path, tool: .codex)
        try executeCacheSQL("UPDATE scan_header SET payload = x'7b'", at: sqlite)
        var repaired = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex, retentionDays: 0)
        repaired.prune(known: [])
        repaired.saveIfDirty(homeDirectory: home.path, tool: .codex)
        let reopened = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex, retentionDays: 0)
        XCTAssertTrue(reopened.entries.isEmpty)
        XCTAssertTrue(reopened.canCompleteScan)
    }

    func testRetentionEmptiedLegacyEntryDoesNotBlockCoverage() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date()
        let oldDate = now.addingTimeInterval(-30 * 86_400)
        var old = CostUsageScanCache(retentionDays: 0)
        old.store([event(oldDate)], for: "vanished.pb", mtime: oldDate, size: 42)
        let legacy = CostUsageScanCache.legacyFileURL(homeDirectory: home.path, tool: .antigravity)
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(old).write(to: legacy)

        var migrated = CostUsageScanCache.load(homeDirectory: home.path, tool: .antigravity, retentionDays: 7, now: now)
        XCTAssertEqual(migrated.lastKnownEvents(for: "vanished.pb")?.count, 0)
        migrated.prune(known: [], cutoff: CostUsageScanner.retentionCutoff(now: now, retentionDays: 7))
        migrated.saveIfDirty(homeDirectory: home.path, tool: .antigravity)
        XCTAssertNil(migrated.lastKnownEvents(for: "vanished.pb"))
        XCTAssertTrue(migrated.allowsHistoryReplacement)
    }

    func testLegacyCheckpointFailureDoesNotLoseRotatedUsageOrPublishedCost() async throws {
        try await assertRotatedUsageSurvivesCacheFailure(corruptHeader: false)
    }

    func testSQLiteHeaderDamageDoesNotLoseRotatedUsageOrPublishedCost() async throws {
        try await assertRotatedUsageSurvivesCacheFailure(corruptHeader: true)
    }

    private func assertRotatedUsageSurvivesCacheFailure(corruptHeader: Bool) async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date()
        let timestamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60))
        let sessions = home.appendingPathComponent(".codex/sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let live = sessions.appendingPathComponent("live.jsonl")
        let rotated = sessions.appendingPathComponent("rotated.jsonl")
        let log = #"{"timestamp":"\#(timestamp)","type":"event_msg","payload":{"type":"token_count","model":"gpt-5","info":{"last_token_usage":{"input_tokens":1000,"output_tokens":100}}}}"#
        try log.write(to: live, atomically: true, encoding: .utf8)
        try log.replacingOccurrences(of: "1000", with: "2000")
            .write(to: rotated, atomically: true, encoding: .utf8)

        let ledger = try UsageEventLedger(url: home.appendingPathComponent("ledger.sqlite3"))
        let baseline = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
        let before = try XCTUnwrap(baseline)
        XCTAssertEqual(before.allTimeRequests, 2)
        XCTAssertGreaterThan(before.allTimeCostUSD, 0)
        let filter = UsageLedgerFixtures.wideFilter(around: now)
        let usageBefore = try await ledger.summary(filter)

        // A pending correction would replace the shared day on a complete
        // scan. Both files contribute to that day, but just one still exists.
        let historyFile = home.appendingPathComponent("cost_history.json")
        let point = try XCTUnwrap(before.dailyHistory.first)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let day = formatter.string(from: point.date)
        let json = #"{"schemaVersion":2,"calculationVersion":\#(CostUsagePricing.calculationVersion),"historyCorrectionVersion":2,"entries":[{"tool":"codex","date":"\#(day)","costUSD":\#(point.costUSD),"totalTokens":\#(point.totalTokens)}]}"#
        try json.write(to: historyFile, atomically: true, encoding: .utf8)
        let history = CostHistoryStore(fileURL: historyFile)

        let sqlite = CostUsageScanCache.fileURL(homeDirectory: home.path, tool: .codex)
        let originalEntries = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex).entries
        XCTAssertEqual(originalEntries.count, 2)
        let rotatedKey = try XCTUnwrap(originalEntries.first { $0.value.events.first?.input == 2_000 }?.key)
        if corruptHeader {
            try executeCacheSQL("UPDATE scan_header SET payload = x'7b'", at: sqlite)
        } else {
            let legacy = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
            _ = try writeLegacy(legacy, home: home)
            try executeCacheSQL("""
                DELETE FROM scan_entries;
                DELETE FROM scan_header;
                DELETE FROM scan_checkpoint;
                CREATE TRIGGER block_header BEFORE INSERT ON scan_header
                BEGIN SELECT RAISE(ABORT, 'synthetic checkpoint failure'); END;
                """, at: sqlite)
        }
        try FileManager.default.removeItem(at: rotated)

        let result = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
        let degraded = try XCTUnwrap(result)
        XCTAssertEqual(degraded.scanCoverage?.isComplete, false)
        let displayed = await history.mergeAndAugment(degraded, retentionDays: 30)
        await history.flushPendingWrites()
        XCTAssertEqual(displayed.allTimeCostUSD, before.allTimeCostUSD)
        XCTAssertEqual(displayed.allTimeTokens, before.allTimeTokens)
        let usageAfter = try await ledger.summary(filter)
        XCTAssertEqual(usageAfter.requests, usageBefore.requests)
        XCTAssertEqual(usageAfter.realTotalTokens, usageBefore.realTotalTokens)
        XCTAssertEqual(usageAfter.costMicros, usageBefore.costMicros)

        if !corruptHeader {
            XCTAssertNil(CostUsageScanCacheDatabase(url: sqlite)?.readHeader())
            try executeCacheSQL("DROP TRIGGER block_header", at: sqlite)
        }
        let next = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
        let recovered = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        XCTAssertEqual(next?.scanCoverage?.isComplete, false)
        XCTAssertEqual(next?.scanCoverage?.liveSourcesComplete, true)
        XCTAssertEqual(recovered.entries[rotatedKey]?.events.first?.input, 2_000)
        let displayedAfterRecovery = await history.mergeAndAugment(try XCTUnwrap(next), retentionDays: 30)
        await history.flushPendingWrites()
        XCTAssertEqual(displayedAfterRecovery.allTimeCostUSD, before.allTimeCostUSD)
        XCTAssertEqual(displayedAfterRecovery.allTimeTokens, before.allTimeTokens)
    }

    private func executeCacheSQL(_ sql: String, at url: URL) throws {
        var pointer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &pointer), SQLITE_OK)
        let connection = try XCTUnwrap(pointer)
        defer { sqlite3_close(connection) }
        XCTAssertEqual(sqlite3_exec(connection, sql, nil, nil, nil), SQLITE_OK)
    }

    // MARK: - A3: dirty tracking

    func testCacheIsCleanUntilSomethingChanges() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let path = "/Users/example/.codex/sessions/a.jsonl"
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)

        var cache = CostUsageScanCache()
        XCTAssertFalse(cache.dirty)
        cache.store([event(mtime)], for: path, mtime: mtime, size: 42)
        XCTAssertTrue(cache.dirty)
        cache.saveIfDirty(homeDirectory: home.path, tool: .codex)
        XCTAssertFalse(cache.dirty)

        // A reuse that changes nothing must not mark the cache dirty, which
        // is what lets a steady-state pass skip rewriting the whole file.
        XCTAssertNotNil(cache.reusable(for: path, mtime: mtime, size: 42))
        cache.prune(known: [path])
        XCTAssertFalse(cache.dirty)

        cache.prune(known: [])
        XCTAssertTrue(cache.dirty, "dropping an entry is a change")
    }

    func testSaveIfDirtyDoesNotTouchTheFileWhenNothingChanged() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let url = CostUsageScanCache.fileURL(homeDirectory: home.path, tool: .codex)

        var cache = CostUsageScanCache()
        cache.store(
            [event(Date(timeIntervalSince1970: 1_700_000_000))],
            for: "/Users/example/.codex/sessions/a.jsonl",
            mtime: Date(timeIntervalSince1970: 1_700_000_000),
            size: 42
        )
        cache.saveIfDirty(homeDirectory: home.path, tool: .codex)
        let firstWrite = try XCTUnwrap(
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        )

        cache.saveIfDirty(homeDirectory: home.path, tool: .codex)
        let secondWrite = try XCTUnwrap(
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        )
        XCTAssertEqual(firstWrite, secondWrite, "a clean cache must not be rewritten")
    }

    // MARK: - Store lifecycle

    func testReloadSeesAReplacementCache() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let path = "/Users/example/.claude/projects/p/a.jsonl"
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)

        var cache = CostUsageScanCache()
        cache.store([event(mtime)], for: path, mtime: mtime, size: 7)
        cache.save(homeDirectory: home.path, tool: .claude)

        // The entry survives a reopen without re-reading the source log.
        var warm = CostUsageScanCache.load(
            homeDirectory: home.path, tool: .claude, retentionDays: nil
        )
        XCTAssertEqual(warm.reusable(for: path, mtime: mtime, size: 7)?.count, 1)

        // Someone else rewrites the file: the previous generation must be abandoned.
        var replacement = CostUsageScanCache()
        replacement.store([], for: "/Users/example/.claude/projects/p/b.jsonl", mtime: mtime, size: 9)
        replacement.save(homeDirectory: home.path, tool: .claude)

        warm = CostUsageScanCache.load(
            homeDirectory: home.path, tool: .claude, retentionDays: nil
        )
        XCTAssertNil(
            warm.reusable(for: path, mtime: mtime, size: 7),
            "an externally rewritten cache file must win over the previous generation"
        )
    }

    func testReloadInvalidatesWhenRetentionChanges() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let path = "/Users/example/.codex/sessions/a.jsonl"
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)

        var cache = CostUsageScanCache(retentionDays: 30)
        cache.store([event(mtime)], for: path, mtime: mtime, size: 7)
        cache.save(homeDirectory: home.path, tool: .codex)

        var other = CostUsageScanCache.load(
            homeDirectory: home.path, tool: .codex, retentionDays: 7
        )
        XCTAssertNil(
            other.reusable(for: path, mtime: mtime, size: 7),
            "a different retention window must not reuse the previous window's events"
        )
    }

    func testPrivacyEraseDropsCacheEntriesAndWitness() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let path = "/Users/example/.codex/sessions/a.jsonl"
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)

        var cache = CostUsageScanCache()
        cache.store([event(mtime)], for: path, mtime: mtime, size: 7)
        cache.save(homeDirectory: home.path, tool: .codex)

        CostUsageScanCache.eraseAll(homeDirectory: home.path, includingWitnesses: true)

        var afterErase = CostUsageScanCache.load(
            homeDirectory: home.path, tool: .codex, retentionDays: nil
        )
        XCTAssertNil(afterErase.reusable(for: path, mtime: mtime, size: 7))
        XCTAssertTrue(afterErase.allowsHistoryReplacement)
    }

    func testLegacyMixedKeysAndToolStateMigrateTogether() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let path = "/Users/example/source\"{with brackets}.jsonl"
        let key = CostUsageScanCache.entryKey(for: path)
        var old = CostUsageScanCache(entries: [
            path: .init(mtime: date, size: 42, events: []),
            key: .init(mtime: date, size: 42, events: [event(date)], usageParserVersion: 8)
        ], parserVersion: 3)
        old.coveredSessions = ["gone-session"]
        let legacy = CostUsageScanCache.legacyFileURL(homeDirectory: home.path, tool: .gemini)
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(old).write(to: legacy)

        var migrated = CostUsageScanCache.load(homeDirectory: home.path, tool: .gemini)
        let entry = migrated.reusableEntry(for: path, mtime: date, size: 42)
        XCTAssertEqual(entry?.events.first?.input, 100)
        XCTAssertEqual(entry?.usageParserVersion, 8)
        XCTAssertEqual(migrated.parserVersion, 3)
        XCTAssertEqual(migrated.coveredSessions, ["gone-session"])
        XCTAssertEqual(migrated.entries.keys.sorted(), [key])
    }

    func testFullSnapshotMatchesReparseAfterAppendTruncateRotationAndDeletion() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let sessions = home.appendingPathComponent(".codex/sessions")
        let archive = home.appendingPathComponent(".codex/archived_sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let file = sessions.appendingPathComponent("session.jsonl")
        let line = #"{"timestamp":"2025-11-05T06:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000,"cached_input_tokens":100,"output_tokens":100}}}}"# + "\n"
        let now = Date(timeIntervalSince1970: 1_762_339_200)
        func compare(_ count: Int) async {
            var incremental = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now)
            CostUsageScanCache.eraseAll(homeDirectory: home.path)
            var rebuilt = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now)
            XCTAssertEqual(incremental?.allTimeRequests, count)
            XCTAssertEqual(rebuilt?.scanCoverage?.isComplete, false)
            incremental?.scanCoverage = nil
            rebuilt?.scanCoverage = nil
            XCTAssertEqual(incremental, rebuilt)
        }

        try line.write(to: file, atomically: true, encoding: .utf8)
        await compare(1)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.utf8))
        try handle.close()
        await compare(2)
        // Same path and a smaller file: the size invalidates its fingerprint.
        try line.write(to: file, atomically: true, encoding: .utf8)
        await compare(1)
        try FileManager.default.moveItem(at: file, to: archive.appendingPathComponent(file.lastPathComponent))
        await compare(1)
        try FileManager.default.removeItem(at: archive.appendingPathComponent(file.lastPathComponent))
        await compare(0)
    }

    func testDamagedSQLiteIsPreservedBeforeRebuilding() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let url = CostUsageScanCache.fileURL(homeDirectory: home.path, tool: .codex)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let damaged = Data(repeating: 65, count: 4096)
        try damaged.write(to: url)

        var cache = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let path = "/Users/example/rollout.jsonl"
        cache.store([event(date)], for: path, mtime: date, size: 42)
        cache.saveIfDirty(homeDirectory: home.path, tool: .codex)

        var reloaded = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        XCTAssertEqual(reloaded.reusable(for: path, mtime: date, size: 42)?.count, 1)
        let quarantine = LastGoodStateFile(url: url, maxBytes: .max)
        let backup = try XCTUnwrap(quarantine.quarantinedNames().last)
        XCTAssertEqual(try Data(contentsOf: url.deletingLastPathComponent().appendingPathComponent(backup)), damaged)
    }

    func testMalformedLegacyCacheRebuildDoesNotChangeIngestedUsage() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let sessions = home.appendingPathComponent(".codex/sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let log = #"{"timestamp":"2025-11-05T06:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000,"output_tokens":100}}}}"#
        try log.write(to: sessions.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8)
        let ledger = try UsageEventLedger(url: home.appendingPathComponent("ledger.sqlite3"))
        let now = Date(timeIntervalSince1970: 1_762_339_200)
        let filter = UsageLedgerFixtures.wideFilter(around: now)
        let before = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
        let usageBefore = try await ledger.summary(filter)
        let database = CostUsageScanCache.fileURL(homeDirectory: home.path, tool: .codex)
        try FileManager.default.removeItem(at: database)
        let legacy = CostUsageScanCache.legacyFileURL(homeDirectory: home.path, tool: .codex)
        let broken = #"{"schemaVersion":9,"entries":{"path":{}"# // invalid entry and incomplete object
        try broken.write(to: legacy, atomically: true, encoding: .utf8)
        let after = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now, eventSink: ledger)
        let usageAfter = try await ledger.summary(filter)
        XCTAssertEqual(before?.allTimeTokens, after?.allTimeTokens)
        XCTAssertEqual(before?.allTimeCostUSD, after?.allTimeCostUSD)
        XCTAssertEqual(after?.scanCoverage?.isComplete, false)
        XCTAssertEqual(usageBefore.requests, usageAfter.requests)
        XCTAssertEqual(usageBefore.realTotalTokens, usageAfter.realTotalTokens)
        XCTAssertEqual(usageBefore.costMicros, usageAfter.costMicros)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        let backup = try XCTUnwrap(LastGoodStateFile(url: legacy, maxBytes: .max).quarantinedNames().last)
        XCTAssertEqual(try String(contentsOf: legacy.deletingLastPathComponent().appendingPathComponent(backup), encoding: .utf8), broken)
    }

    // MARK: - Codex partial-read guard

    func testUnreadableCodexFileIsNotCachedAsEmpty() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let sessions = home
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

        let now = Date(timeIntervalSince1970: 1_762_339_200)
        let logURL = sessions.appendingPathComponent("session.jsonl")
        let line = """
        {"type":"event_msg","timestamp":"2025-11-05T06:00:00.000Z","payload":\
        {"type":"token_count","model":"gpt-5","info":{"total_token_usage":\
        {"input_tokens":1000,"cached_input_tokens":0,"output_tokens":100}}}}
        """
        try line.write(to: logURL, atomically: true, encoding: .utf8)
        // Unreadable, but still present with a live mtime/size.
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o000))],
            ofItemAtPath: logURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o600))],
                ofItemAtPath: logURL.path
            )
        }
        // Mode bits do not stop root, and this test is entirely about the
        // failed-read path.
        try XCTSkipUnless(
            (try? Data(contentsOf: logURL)) == nil,
            "this process can read a 0o000 file; skipping the failed-read case"
        )

        let blocked = await CostUsageScanner.scan(
            tool: .codex, homeDirectory: home.path, now: now
        )
        XCTAssertEqual(blocked?.allTimeTokens, 0)

        var cache = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        let values = try logURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let mtime = try XCTUnwrap(values.contentModificationDate)
        let size = Int64(try XCTUnwrap(values.fileSize))
        XCTAssertNil(
            cache.reusable(for: logURL.path, mtime: mtime, size: size),
            "a file we failed to read must not be cached as empty against its live fingerprint"
        )

        // Once it is readable again the same fingerprint must still produce
        // the real events — which it cannot if the empty result was cached.
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o600))],
            ofItemAtPath: logURL.path
        )
        let recovered = await CostUsageScanner.scan(
            tool: .codex, homeDirectory: home.path, now: now
        )
        XCTAssertEqual(recovered?.allTimeTokens, 1_100)
    }

    func testUnreadableClaudeFileIsNotCachedAsEmpty() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let project = home
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent("-Users-example-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)

        let now = Date(timeIntervalSince1970: 1_762_339_200)
        let logURL = project.appendingPathComponent("session.jsonl")
        let line = """
        {"type":"assistant","timestamp":"2025-11-05T06:00:00.000Z","sessionId":"s1",\
        "requestId":"r1","message":{"id":"m1","model":"claude-sonnet-4-5",\
        "usage":{"input_tokens":1000,"output_tokens":100}}}
        """
        try line.write(to: logURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o000))],
            ofItemAtPath: logURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o600))],
                ofItemAtPath: logURL.path
            )
        }
        try XCTSkipUnless(
            (try? Data(contentsOf: logURL)) == nil,
            "this process can read a 0o000 file; skipping the failed-read case"
        )

        let blocked = await CostUsageScanner.scan(
            tool: .claude, homeDirectory: home.path, now: now
        )
        XCTAssertEqual(blocked?.allTimeTokens, 0)

        var cache = CostUsageScanCache.load(homeDirectory: home.path, tool: .claude)
        let values = try logURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let mtime = try XCTUnwrap(values.contentModificationDate)
        let size = Int64(try XCTUnwrap(values.fileSize))
        XCTAssertNil(
            cache.reusable(for: logURL.path, mtime: mtime, size: size),
            "a Claude file we failed to read must not be cached as empty against its live fingerprint"
        )
    }
}
