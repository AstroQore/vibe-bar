import SQLite3
import XCTest
@testable import VibeBarCore

final class CostScanNormalLifecycleTests: XCTestCase {
    func testArchivePreservesSnapshotAndAllowsCorrection() async throws {
        try await exerciseLifecycle(throughDeletion: false)
    }

    func testNormalDeletionAndRetentionUseMainCorrectionAndRollupRules() async throws {
        try await exerciseLifecycle(throughDeletion: true)
    }

    private func exerciseLifecycle(throughDeletion: Bool) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("VibeBarScanLifecycle-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let active = home.appendingPathComponent(".codex/sessions/2026/11/05")
        let archive = home.appendingPathComponent(".codex/archived_sessions")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let ledgerURL = home.appendingPathComponent("usage.sqlite3")
        let ledger = try UsageEventLedger(url: ledgerURL)
        let calendar = Calendar.current
        let now = calendar.startOfDay(for: Date()).addingTimeInterval(36_000)
        let recentDate = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: now))
        let oldDate = try XCTUnwrap(calendar.date(byAdding: .day, value: -10, to: now))
        let iso = ISO8601DateFormatter()
        let recent = iso.string(from: recentDate)
        let old = iso.string(from: oldDate)
        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.dateFormat = "yyyy-MM-dd"
        let day = dayFormatter.string(from: recentDate)
        let firstID = "00000000-0000-4000-8000-000000000001"
        let secondID = "00000000-0000-4000-8000-000000000002"
        let first = active.appendingPathComponent("rollout-\(day)T10-00-00-\(firstID).jsonl")
        let second = active.appendingPathComponent("rollout-\(day)T10-00-00-\(secondID).jsonl")
        func record(_ session: String, _ response: String, _ date: String, _ tokens: Int) -> String {
            #"{"timestamp":"\#(date)","type":"token_usage_record","payload":{"thread_id":"\#(session)","turn_id":"turn","response_id":"\#(response)","model":"gpt-5","usage":{"input_tokens":\#(tokens),"output_tokens":0}}}"# + "\n"
        }
        func execute(_ sql: String) throws {
            var connection: OpaquePointer?
            XCTAssertEqual(sqlite3_open(ledgerURL.path, &connection), SQLITE_OK)
            defer { sqlite3_close(connection) }
            // The open ledger may still be writing; wait instead of failing with SQLITE_BUSY.
            sqlite3_busy_timeout(connection, 5_000)
            XCTAssertEqual(sqlite3_exec(connection, sql, nil, nil, nil), SQLITE_OK)
        }
        func scan(_ stage: String, retention: Int = 30, expected: Int, expectedRecent: Int) async throws -> CostSnapshot {
            try execute("""
                INSERT OR REPLACE INTO ledger_meta VALUES ('rollup_rebuild_pending:codex', '1');
                DELETE FROM ingested_files WHERE tool = 'codex';
                UPDATE usage_daily_rollups SET fresh_input = 9000 WHERE tool = 'codex' AND day = '\(day)';
                """)
            let scanned = await CostUsageScanner.scan(
                tool: .codex, homeDirectory: home.path, now: now, retentionDays: retention, eventSink: ledger
            )
            let snapshot = try XCTUnwrap(scanned)
            XCTAssertEqual(snapshot.scanCoverage?.isComplete, true, stage)
            XCTAssertEqual(snapshot.allTimeTokens, expected, stage)
            let pending = try await ledger.isRollupRebuildPending(.codex)
            XCTAssertFalse(pending, stage)
            let historyURL = home.appendingPathComponent("history-\(stage).json")
            let seeded = #"{"schemaVersion":2,"calculationVersion":\#(CostUsagePricing.calculationVersion),"historyCorrectionVersion":7,"entries":[{"tool":"codex","date":"\#(day)","costUSD":90,"totalTokens":9000}]}"#
            try seeded.write(to: historyURL, atomically: true, encoding: .utf8)
            let history = CostHistoryStore(fileURL: historyURL)
            let corrected = await history.mergeAndAugment(snapshot, retentionDays: retention)
            await history.flushPendingWrites()
            XCTAssertEqual(corrected.dailyHistory.first(where: { dayFormatter.string(from: $0.date) == day })?.totalTokens,
                           expectedRecent, stage)

            let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
            XCTAssertEqual(summary.realTotalTokens, Int64(expected), stage)
            if throughDeletion, let path = ProcessInfo.processInfo.environment["VIBEBAR_SCAN_PARITY"] {
                let output = URL(fileURLWithPath: path)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try encoder.encode(snapshot).write(to: output.appendingPathComponent("\(stage)-scan.json"))
                try encoder.encode(corrected).write(to: output.appendingPathComponent("\(stage)-history.json"))
            }
            return snapshot
        }

        let original = record(firstID, "old", old, 100) + record(firstID, "recent", recent, 200)
        try original.write(to: first, atomically: true, encoding: .utf8)
        try record(secondID, "other", recent, 400).write(to: second, atomically: true, encoding: .utf8)
        _ = try await scan("add", expected: 700, expectedRecent: 600)
        try await ledger.rollupAndPrune(now: now, detailDays: 0, retentionDays: 30)
        let handle = try FileHandle(forWritingTo: first)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(record(firstID, "append", recent, 300).utf8))
        try handle.close()
        let appended = try await scan("append", expected: 1000, expectedRecent: 900)
        try FileManager.default.moveItem(at: first, to: archive.appendingPathComponent(first.lastPathComponent))
        let archived = try await scan("archive", expected: 1000, expectedRecent: 900)
        XCTAssertEqual(appended, archived)
        if throughDeletion {
            try FileManager.default.removeItem(at: second)
            _ = try await scan("delete", expected: 600, expectedRecent: 500)
            try await ledger.rollupAndPrune(now: now, detailDays: 0, retentionDays: 7)
            _ = try await scan("retention", retention: 7, expected: 500, expectedRecent: 500)
        }
    }
}
