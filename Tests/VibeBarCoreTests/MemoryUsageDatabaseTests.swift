import SQLite3
import XCTest
@testable import VibeBarCore

final class MemoryUsageDatabaseTests: XCTestCase {
    func testQueryRetentionCapsRowsAndExpiresOldEvents() throws {
        let vault = try MemoryTestVault()
        try FileManager.default.createDirectory(at: vault.sidecar, withIntermediateDirectories: true)
        let url = vault.sidecar.appendingPathComponent("usage.sqlite3")
        let now = MemoryTestVault.fixedNow
        let usage = try XCTUnwrap(MemoryUsageDatabase(url: url, now: now))
        func log(_ query: String, at date: Date) {
            usage.record(MemoryQueryEvent(
                date: date, tool: .search, query: query, scope: nil, domain: nil,
                grade: .zero, ids: [], client: "test"
            ))
        }
        log("expired", at: now.addingTimeInterval(-31 * 86_400))
        for index in 0..<5_003 { log("query \(index)", at: now) }

        let recent = usage.recentMisses(domain: nil, scope: nil, now: now)
        XCTAssertEqual(recent.count, 5_000)
        XCTAssertEqual(recent.first?.query, "query 5002")
        XCTAssertEqual(recent.last?.query, "query 3")

        let later = now.addingTimeInterval(31 * 86_400)
        XCTAssertTrue(usage.recentMisses(domain: nil, scope: nil, now: later).isEmpty)
        let db = try XCTUnwrap(TimelineSQLite(url: url))
        defer { db.close() }
        let statement = try XCTUnwrap(db.prepare("SELECT COUNT(*) FROM query_log"))
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int64(statement, 0), 0)
    }
}
