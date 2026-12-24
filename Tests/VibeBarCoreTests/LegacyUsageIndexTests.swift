import SQLite3
import XCTest
@testable import VibeBarCore

final class LegacyUsageIndexTests: XCTestCase {
    func testUsageIndexThreeToFourKeepsNativeRowsAndCanReenter() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SyncDatabase(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try db.exec(SyncStore.usageIndexSchema)
        try db.exec("""
            CREATE TABLE usage_index_format (version INTEGER PRIMARY KEY);
            INSERT INTO usage_index_format VALUES (3);
            INSERT INTO usage_local_ids VALUES ('native-example','codex',42);
            INSERT INTO usage_index_heads VALUES ('peer',9);
            """)
        try SyncStore.prepareUsageIndex(db)
        XCTAssertEqual(try db.all("SELECT version FROM usage_index_format").first?.first?.int, 4)
        XCTAssertEqual(try db.all("SELECT ts FROM usage_local_ids WHERE id='native-example'").first?.first?.int, 42)
        XCTAssertTrue(try db.all("SELECT head FROM usage_index_heads").isEmpty)
        try db.exec("INSERT INTO usage_index_heads VALUES ('peer',10)")
        try SyncStore.prepareUsageIndex(db)
        XCTAssertEqual(try db.all("SELECT head FROM usage_index_heads").first?.first?.int, 10)
    }

    func testStoragePauseAtGapLimitKeepsPreviouslyUnknownHoursCovered() {
        let old = (0..<16).map { index in
            let start = Int64(index) * 7200
            return UsageSummaryInput.Gap(from: start, to: start + 3600, reason: "out_of_bounds")
        }
        let paused = LegacyUsageForwarding.gapsWhilePaused(old, from: 1_000_800)
        XCTAssertEqual(paused.count, 16)
        XCTAssertEqual(paused.last?.reason, "storage_limit")
        XCTAssertEqual(paused.last?.from, old.last?.from)
        XCTAssertNil(paused.last?.to)
        for gap in old {
            XCTAssertTrue(paused.contains { candidate in
                (candidate.from ?? .min) <= (gap.from ?? .min) && (candidate.to ?? .max) >= (gap.to ?? .max)
            })
        }
    }

    func testMalformedPartCannotReplaceLastTrustedCompleteHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SyncStore(homeDirectory: directory.path)
        let via = "00000000-0000-4000-8000-000000000001"
        let owner = "00000000-0000-4000-8000-000000000002"
        let subject = UsageSummaryInput.subjectID(workspace: owner, producer: via)
        let fixture = LegacyForwardingWireTests.fixture(via: via, subject: subject)
        let part = try XCTUnwrap(UsageSummaryInput.legacyHour(fixture))
        let coverage = try XCTUnwrap(LegacyUsageForwarding.coverage(
            via: via, subject: subject, state: "complete", first: 1, snapshot: 1, imported: 1,
            frontier: part.hour + 3600, facts: part.facts, excluded: 0, gaps: [], now: part.hour
        ))
        let accepted = try await store.verifyLegacyIndex(owner: owner, subject: subject, head: 1, hash: "first",
                                                        coverage: coverage, parts: [fixture])
        XCTAssertTrue(accepted)
        let malformed = fixture.setting("facts", .array(part.facts.map { $0.json.setting("ex", .string("context_size")) }))
        let rejected = try await store.verifyLegacyIndex(owner: owner, subject: subject, head: 2, hash: "second",
                                                        coverage: coverage, parts: [malformed])
        XCTAssertFalse(rejected)
        let trusted = try await store.trustedLegacyIndex()
        XCTAssertEqual(trusted.first?.head, 1)
        XCTAssertEqual(trusted.first?.facts, part.facts)
    }
}

enum LegacyForwardingWireTests {
    static func fixture(via: String, subject: String) -> SyncJSON {
        let hour = "2026-08-03T06:00:00Z"
        let t = UsageSummaryInput.hourValue(hour)!
        return .object([
            "schema": .int(1), "kind": .string("usage_legacy_hour"),
            "id": .string("v1/\(subject)/codex/2026-08-03T06/0"),
            "via": .string(via), "subject": .string(subject), "hour": .string(hour), "tool": .string("codex"),
            "facts": .array([.object([
                "lid": .string(UsageSummaryInput.legacyID(workspace: via, producer: via, eventKey: "synthetic")),
                "t": .int(t), "m": .string("example"), "in": .int(10), "out": .int(5),
                "cr": .int(0), "cw": .int(0), "rs": .int(0), "tl": .int(0), "total": .null,
                "n": .int(1), "tier": .null, "acct": .string("exact"), "p": .int(1), "g": .int(1), "ex": .null
            ])])
        ])
    }
}
