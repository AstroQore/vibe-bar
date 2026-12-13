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

        let recent = usage.recentMisses(domain: nil, scope: nil, now: now, limit: 5_001)
        XCTAssertEqual(recent.count, 5_000)
        XCTAssertEqual(recent.first?.query, "query 5002")
        XCTAssertEqual(recent.last?.query, "query 3")

        let later = now.addingTimeInterval(31 * 86_400)
        XCTAssertTrue(usage.recentMisses(domain: nil, scope: nil, now: later, limit: 5_001).isEmpty)
        let db = try XCTUnwrap(TimelineSQLite(url: url))
        defer { db.close() }
        let statement = try XCTUnwrap(db.prepare("SELECT COUNT(*) FROM query_log"))
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int64(statement, 0), 0)
    }

    func testHitWriteRollsBackPartialBatchAndAcceptsNextWrite() throws {
        let vault = try MemoryTestVault()
        try FileManager.default.createDirectory(at: vault.sidecar, withIntermediateDirectories: true)
        let url = vault.sidecar.appendingPathComponent("usage.sqlite3")
        let now = MemoryTestVault.fixedNow
        let usage = try XCTUnwrap(MemoryUsageDatabase(url: url, now: now))
        XCTAssertTrue(usage.counts().isEmpty)
        let db = try XCTUnwrap(TimelineSQLite(url: url))
        defer { db.close() }
        XCTAssertTrue(db.exec("""
            CREATE TRIGGER refuse_second_hit BEFORE INSERT ON hits
            WHEN (SELECT COUNT(*) FROM hits) > 0
            BEGIN SELECT RAISE(ABORT, 'fixture write error'); END
            """))
        usage.record(notes: ["first", "second"], device: "fixture", at: now)
        XCTAssertTrue(usage.counts().isEmpty, "a failed batch must roll back all its inserts")

        XCTAssertTrue(db.exec("DROP TRIGGER refuse_second_hit"))
        usage.record(notes: ["recovered"], device: "fixture", at: now)
        XCTAssertEqual(usage.counts(), ["recovered": 1])
        usage.record(MemoryQueryEvent(
            date: now, tool: .search, query: " \n\t ", scope: " ", domain: nil, grade: .zero, ids: [], client: "test"
        ))
        XCTAssertTrue(usage.recentMisses(domain: nil, scope: nil, now: now, limit: 10).isEmpty)
        let statement = try XCTUnwrap(db.prepare("SELECT query, scope FROM query_log"))
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertNil(db.columnText(statement, 0))
        XCTAssertNil(db.columnText(statement, 1))
    }

}
