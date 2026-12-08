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
        XCTAssertTrue(lineage.prefersRemoteSetting(local: d.hash, remote: c.hash))
        XCTAssertFalse(lineage.prefersRemoteSetting(local: d.hash, remote: b.hash))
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

    private func version(_ text: String, after base: SyncLibraryVersion? = nil) -> SyncLibraryVersion {
        SyncLibraryVersion(content: Data(text.utf8), base: base?.hash)
    }
}
