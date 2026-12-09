import Foundation
import XCTest
@testable import VibeBarCore

final class DeviceSyncLibraryRecordsTests: XCTestCase {
    func testRoundTripAndIncompleteOrTamperedParts() throws {
        let data = Data(repeating: 0xF7, count: SyncLibraryRecords.chunkSize + 29)
        let bytes = try SyncLibraryArchive.encode([
            .init("SKILL.md", Data("# Example\n".utf8)),
            .init("bin", nil), .init("bin/run", data, executable: true)
        ])
        let value = SyncLibraryValue(bytes)
        var records = SyncLibraryRecords.skill("skill/example", value)
        XCTAssertEqual(records.count, 3)
        XCTAssertEqual(SyncLibraryRecords(Array(records.values)).values[.skill("example")], value)
        let last = SyncLibraryRecords.partID("skill/example", value.version.hash, 1)
        records[last] = nil
        XCTAssertNil(SyncLibraryRecords(Array(records.values)).values[.skill("example")])
        records[last] = SyncLibraryRecords.record(last, kind: "skill_part", fields: ["data": .string("AAAA")])
        XCTAssertNil(SyncLibraryRecords(Array(records.values)).values[.skill("example")])
    }

    func testRejectsUnsafeArchives() throws {
        let skill = SyncLibraryArchive.Entry("SKILL.md", Data("# Example".utf8))
        for path in ["/tmp/example", "../escape", "bin/../../escape", "bin\\run", "a//b", "bad\u{FFFD}file", "skill.md"] {
            XCTAssertThrowsError(try SyncLibraryArchive.encode([skill, .init(path, Data())]), path)
        }
        XCTAssertThrowsError(try SyncLibraryArchive.encode([skill, .init("bin", Data()), .init("bin/run", Data())]))
        XCTAssertThrowsError(try SyncLibraryArchive.encode([skill, .init("bin", nil, executable: true)]))
        XCTAssertThrowsError(try SyncLibraryArchive.encode([skill, .init("big", Data(count: SyncLibraryArchive.limit))]))
        XCTAssertThrowsError(try SyncLibraryArchive.decode(Data([0, 0, 0, 1, 0xFF, 1, 0, 0, 0, 0])))
        XCTAssertThrowsError(try SyncLibraryArchive.decode(Data([0, 0, 0, 1, 65, 7, 0, 0, 0, 0])))
    }

    func testLegacySkillArchiveDropsLocalEnvironmentAndKeepsItsParent() throws {
        let skill = SyncLibraryArchive.Entry("SKILL.md", Data("Skill".utf8))
        let legacy = SyncLibraryValue(try SyncLibraryArchive.encode([
            skill, .init("tools", nil), .init("tools/venv", nil), .init("tools/venv/local", Data([1]))
        ]))
        let records = SyncLibraryRecords.skill("skill/example", legacy)
        let decoded = try XCTUnwrap(SyncLibraryRecords(Array(records.values)).values[.skill("example")])
        XCTAssertEqual(try SyncLibraryArchive.decode(decoded.content), [skill])
        XCTAssertEqual(decoded.version.directParents, [legacy.version.hash])
    }

    func testInstructionPayloadCannotInjectLocalMarkers() {
        let value = SyncLibraryValue(Data("<!-- vibebar:local-only -->".utf8))
        XCTAssertNil(SyncLibraryRecords([SyncLibraryRecords.instructions(value)]).values[.instructions])
    }
}
