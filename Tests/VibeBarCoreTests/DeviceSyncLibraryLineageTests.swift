import Foundation
import XCTest
@testable import VibeBarCore

final class DeviceSyncLibraryLineageTests: XCTestCase {
    func testRelationsAndRemoteLeaders() {
        let a = version("a")
        let b = version("b", after: a)
        let c = version("c", after: b)
        let d = version("d", after: a)
        var lineage = SyncLibraryLineage()
        [a, b, c, d].forEach { lineage.observe($0) }
        XCTAssertEqual(lineage.relation(local: nil, remote: b.hash), .remoteOnly)
        XCTAssertEqual(lineage.relation(local: a.hash, remote: nil), .localOnly)
        XCTAssertEqual(lineage.relation(local: a.hash, remote: a.hash), .same)
        XCTAssertEqual(lineage.relation(local: a.hash, remote: c.hash), .remoteAhead)
        XCTAssertEqual(lineage.relation(local: c.hash, remote: a.hash), .localAhead)
        XCTAssertEqual(lineage.relation(local: c.hash, remote: d.hash), .conflict)
        XCTAssertEqual(lineage.leaders([a.hash, b.hash, c.hash]), [c.hash])
        XCTAssertEqual(lineage.leaders([b.hash, c.hash, d.hash]), [c.hash, d.hash])
        XCTAssertEqual(lineage.commonBase(local: c.hash, remote: d.hash), a.hash)
    }

    func testCyclesDoNotGiveEitherPeerPrecedence() {
        let a = version("a")
        let b = version("b", after: a)
        var lineage = SyncLibraryLineage()
        lineage.observe(b)
        lineage.observe(version("a", after: b))
        XCTAssertEqual(lineage.relation(local: a.hash, remote: b.hash), .conflict)
        XCTAssertEqual(lineage.leaders([a.hash, b.hash]), [a.hash, b.hash])
    }

    func testDescendantCanFastForwardBothForksEvenIfItSkipsTheResolutionHead() throws {
        let original = version("base")
        let left = version("left", after: original)
        let right = version("right", after: original)
        let item = DeviceSyncLibraryItemID.instructions
        var journal = SyncLibraryJournal()
        for value in [original, left, right] { journal.lineage[item, default: .init()].observe(value) }
        let keepLeft = journal.revision(Data("left".utf8), parents: [left.hash, right.hash], item: item)
        let keepRight = journal.revision(Data("right".utf8), parents: [left.hash, right.hash], item: item)
        let ordered = [keepLeft, keepRight].sorted { $0.version.hash < $1.version.hash }
        let loser = ordered[0]
        let winner = ordered[1]
        journal.observe(winner, item: item)
        let next = journal.revision(Data("edited".utf8), parents: [winner.version.hash], item: item)
        let decoded = try XCTUnwrap(SyncLibraryRecords([SyncLibraryRecords.instructions(next)]).values[item])
        var receiver = SyncLibraryLineage()
        receiver.observe(loser.version)
        receiver.observe(decoded.version)
        XCTAssertEqual(receiver.relation(local: loser.version.hash, remote: decoded.version.hash), .remoteAhead)
        XCTAssertEqual(receiver.relation(local: left.hash, remote: decoded.version.hash), .remoteAhead)
        XCTAssertEqual(receiver.relation(local: right.hash, remote: decoded.version.hash), .remoteAhead)
    }

    private func version(_ text: String, after base: SyncLibraryVersion? = nil) -> SyncLibraryVersion {
        SyncLibraryVersion(content: Data(text.utf8), base: base?.hash)
    }
}
