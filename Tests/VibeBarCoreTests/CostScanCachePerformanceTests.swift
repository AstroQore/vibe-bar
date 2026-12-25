import XCTest
@testable import VibeBarCore

final class CostScanCachePerformanceTests: XCTestCase {
    private func makeTempHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarScanCacheTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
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

    func testMigratesALegacyCacheLargerThanTheOldSixtyFourMegabyteCap() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        // Padding a cached model name is the cheapest way to get a genuinely
        // oversized file without synthesising millions of events.
        let padded = String(repeating: "m", count: 65 * 1024 * 1024)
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
        XCTAssertGreaterThan(size, 64 * 1024 * 1024)

        let loaded = CostUsageScanCache.load(homeDirectory: home.path, tool: .codex)
        XCTAssertEqual(loaded.entries.count, 1, "an oversized cache must still be reused")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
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

    func testErasingTheCacheDropsTheEntries() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let path = "/Users/example/.codex/sessions/a.jsonl"
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)

        var cache = CostUsageScanCache()
        cache.store([event(mtime)], for: path, mtime: mtime, size: 7)
        cache.save(homeDirectory: home.path, tool: .codex)

        CostUsageScanCache.eraseAll(homeDirectory: home.path)

        var afterErase = CostUsageScanCache.load(
            homeDirectory: home.path, tool: .codex, retentionDays: nil
        )
        XCTAssertNil(afterErase.reusable(for: path, mtime: mtime, size: 7))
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
            let incremental = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now)
            CostUsageScanCache.eraseAll(homeDirectory: home.path)
            let rebuilt = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now)
            XCTAssertEqual(incremental?.allTimeRequests, count)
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
        XCTAssertEqual(before, after)
        XCTAssertEqual(usageBefore.requests, usageAfter.requests)
        XCTAssertEqual(usageBefore.realTotalTokens, usageAfter.realTotalTokens)
        XCTAssertEqual(usageBefore.costMicros, usageAfter.costMicros)
        XCTAssertEqual(try String(contentsOf: legacy, encoding: .utf8), broken)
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
